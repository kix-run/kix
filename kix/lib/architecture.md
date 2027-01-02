# kix/lib architecture

A map of the compiler for a maintainer who edits it. It names the parts, the
order they run in, and the file that owns each decision. The detail of one
file lives in that file's header comment and its function comments, so read
the file before you change it. `flowcharts.md` explains the central idea,
string context as a dependency channel, with one example. To write a package,
read `docs/src/content/docs/reference/` and
`.claude/skills/package-authoring/SKILL.md` instead.

## Rings and the import rule

The tree is ordered by ring. The deeper the ring, the more depends on it and
the higher the bar for a change.

```
core/     Ring 0: the artifact. Sealing, string context, facts, error records, kind tables, PackageInstance and Activation.
vocab/    The helpers packages read as `kix.*`. Sits above core/.
scope/    Ring 1: the authoring surface a package receives as `scope`. Builders, validators, labels.
eval/     Ring 1: the pipeline. Module evaluation, dependency resolution, the fixpoints, edge analysis, hooks, checks.
helm/     Chart import (`helm.nix` is its entry). Renders charts and wraps their objects for scope.
plugins/  Ring 2: cross-cutting layers that attach only through hooks (netpol, availability, custom-resource-metrics).
rules/    The registry of finding names and the built-in scorecard rules.
```

Imports point down the rings, never up:

- `core/` imports only `core/`. The test `lib-core-ring` checks this. When a
  core function needs a fact from a higher ring, such as the names in
  `rules/registry.nix`, the caller passes it in.
- `vocab/` files import `core/` and each other, never `eval/`, `scope/`, or
  `plugins/`. `vocab/default.nix` also imports `scorecard.nix`,
  `rules/registry.nix`, `surface.nix`, `library-version.nix`, and
  `kix/contracts`, and `vocab/expose.nix` imports `kix/contracts`.
  `kix/contracts/default.nix` imports only leaf vocab files, never
  `vocab/default.nix`, so the two do not import each other.
- `scope/` imports `core/`, `vocab/`, `scorecard.nix`, `rules/registry.nix`,
  and two leaf files of `eval/` (`pod-security.nix`, `approvals.nix`).
- `eval/` imports everything below it, including `scope/`.
- `helm/` imports `core/`, `helm-dag.nix`, and `eval/helpers.nix`.
- `plugins/` import `core/` and `eval/edges.nix`. `modules.nix` loads the
  plugin modules, and `flavors/platform-network-policy.nix` reads
  `plugins/netpol/standard.nix`. `eval/` and `scope/` import no plugin file.
  They reach a plugin through its hooks and the options it declares.
- `rules/` import `core/`, and `rules/security.nix` reads
  `plugins/netpol/widening.nix` for the texts of one rule.

Add a cross-cutting concern as a plugin that registers hooks, and keep it
out of `eval/` and `scope/`. Availability is the model: the levels, ceilings,
failure domains, `replicasPerDomain` and `surge` (with the instance's entry
winning over the builder's), and their checks are core
(`core/availability.nix`, `eval/availability.nix`), so a cluster without the
availability plugin still resolves levels and enforces ceilings. It loses
only the derived topology spread, the Deployment rollout strategy, and
PodDisruptionBudgets. The checks of replicas per node or zone read the
placement from the final manifest, so they hold for whoever wrote it:
`core/availability.nix` `separationProblems` decides whether a pod spec
keeps a set's replicas apart, and the build check ([K3077]), the scorecard
rule `reliability.replicasSeparated`, and `operandProblems` (for pods an
operator renders) all call it.

## The three `kix` sets

A package function receives the `kix` that `vocab/default.nix` builds, which
`eval/instance.nix` extends per instance. A cluster definition reads the one
`default.nix` builds (`kix.lib` in a flake). A cluster module receives the one
`eval/cluster.nix` passes in `specialArgs`. `surface.nix` lists every name in
the three sets and the sets that offer it, and a builder that defines a name
it does not list stops evaluation.

## Evaluation pipeline

```
flake.nix → mkFlake.nix → default.nix → buildCluster (eval/cluster.nix)
  1. evalModules over modules.nix, which imports the plugin modules
  2. approve-only blocks split off, auto-instantiation (eval/auto.nix), merge
  3. namespaces: real, or a sentinel (`_` prefix) whose records go to cluster.recordNamespace
  4. resolution index (eval/resolve.nix), roles index (eval/roles.nix), the dns provider
  5. phase 1: call each package with a placeholder scope, find its dependencies,
     resolve each once (`resolutions`), collect config injections
  6. config fixpoint (`instanceEvaluations`): every instance's config, once
  7. instance fixpoint (`clusterInstances`): evaluateInstance (eval/instance.nix)
       mkScope (scope/) → build entries merged with mergeCollide (parts fixpoint, overlays)
       → each workload: shapeWorkload → checkAndSealWorkload → sealWorkload
           (edges, DNS dependency, workloadInterceptors, spec and podSpec merge, requires splice, seal)
       → drain _build.injectedResources → instanceProcessors → instance checks
       → PackageInstance → view
  8. clusterProcessors → scorecard → Activation, package index, activation index
  9. `checks`: the cluster checks (eval/checks/), forced in a fixed order;
     failed assertions last, together in one error
  → mkManifests (default.nix) → YAML directory
```

Each pass reads only the settled results of the one before it. The config
fixpoint lets a `deps.<arg>.config` function read a consumer's config without
building anything. The instance fixpoint lets an instance read another's
`out`, and the parts fixpoint lets an instance's parts refer to each other.
Phase 1 and the instance call the package with the same availability and
`kix` (`packageInputs`). The instance checks a dependency against
`deps.<arg>.instanceOf` or `deps.<arg>.contract`
(`eval/dependency-checks.nix`) when something reads its
`out`, so the check comes before the code that needs the fields.

## The sealed resource

`mkResource` (`core/resource.nix`) seals a manifest with `builtins.toFile`.
The store path is the resource's identity, and a dependency is the store path
of another resource in the manifest's string context. Nothing declares an edge
by hand, except `requires` and `extraDeps` for ordering without a reference.
`sealWith` (`scope/builders.nix`) adds one such order itself: an alert rule comes
after the instance's `programs` (`eval/instance.nix`).
`kix.run/depends-on` records every edge, tagged by kind. Sealing is one-way, so
anything that adds a dependency to a workload runs before the seal, in
`sealWorkload`.

String context carries two channels. Identity paths order the deploy. Fact
tokens (`core/facts.nix`) say "dialing this value reaches these pods on these
ports". Address fields of `out` mint them, non-workload resources conduct them,
and workloads terminate them, where `eval/edges.nix` turns them into network
edges and DNS dependencies. They are stripped before the seal.

A sealed resource has a public surface and one private record:

- Public: `out`, `manifest`, `rawManifest`, `outPath`, the identity fields
  (`apiVersion`, `kind`, `name`, `namespace`, `requires`, `extraDeps`),
  `factTokens`, a workload's `rawSelector`, and `_warnings`, the channel for
  warnings outside the manifest.
- `_build`: what the build keeps about the object outside the manifest.
  `kind` (from `core/resource.nix`); `builtBy`, `needs`, `accept`, and
  `cloudIdentity` (from `sealWith`); `injectedResources`, `fromChart`,
  `hookMarks`, `availability`, `replicasPerDomain`, and `surge` (from
  `sealWorkload`);
  `acceptAbsent` (on chart objects).
  A layer adds fields with `r._build // { ... }`. A reader writes
  `r._build.<field> or <default>`, because an import marker or a hook's
  object may lack a field. The test `package-private-names` keeps packages
  off it.

`out.identityHash` moves when the object or anything it depends on moves, and
orders the deploy. `out.contentHash` moves only when the object's own data
moves, and drives pod restarts. `core/resource.nix` explains both.

## Other invariants

- A custom kind is declared once through `declareKind`
  (`core/kind-decl.nix`), from `scope.mkCRD`, `scope.mkCRDRef`, a
  `kix.mkImport` `crds` entry, or a chart's `kinds`. The declaration carries
  `factBehavior` (terminate or conduct), `readiness`, `holdsData`,
  `controller`, `usesAtLeast`, and `replaceOnChange`, and
  `cluster.factBehavior` may override the first per kind.
- `readiness` is one ready rule (`path` with `equals`, `notEquals`, or
  `present`, a `condition`, or `everyCondition` for a list of entries with
  their own conditions) and the optional keys `failed`, `observedGeneration`,
  `pendingRestart`, and `dependentsWaitFor` (`validateReadiness`). The CLI
  reads them from the `kix.run/readiness` annotation and names no kind.
- A package does not grant itself risk. The cluster approves each Pod
  Security control above its floor in `instances.<ns>.<name>.approve`
  (`eval/approvals.nix`), and a package builds a PersistentVolumeClaim only as
  its root.
- An import marker (`mkSecretRef`, `mkServiceRef`, `kix.mkImport`) is a node
  of the graph only: the CLI checks that its target exists and writes no
  object for it.
- `ownership.cede` writes `kix.run/cede-fields`, the fields the CLI leaves to
  a controller on apply.
- Values decided outside the build live in committed pin files (`kix.pins`),
  applied per instance by `eval/instance-pins.nix`.
- Kix knows that an RBAC rule came from upstream only by a marker in the
  string context of its resource names. `scope.rbac.vendored` and the chart
  wrapper (`helm/wrap.nix`) add it, `core/resource.nix` keeps it out of
  the sealed file, and the cluster reads it from `rawManifest` before it
  strips context (`eval/validate-rbac.nix`). No option or attribute marks a
  rule, so a rule that a package or cluster definition writes is always
  checked in full.

**`parts.root` aliases a named part.** The cluster collects an instance's
parts without the `root` key (`instancePartResources` in `eval/helpers.nix`),
so a package sets `root = self.<part>`.

## Extension points

**Hooks.** A plugin registers hooks in three channels (`modules.nix` declares
them, `eval/hooks.nix` collects and shape-checks them). A hook is
`ctx → result` or `{ priority ? 1000; fn; }`, run by ascending priority, then
name.

- `workloadInterceptors`: `{ requires, resources, warnings, podSpec, spec, marks }`,
  inside `sealWorkload` before the seal. `requires` joins the workload's
  dependencies. `resources` ride `_build.injectedResources` and are drained
  after the parts fixpoint. `podSpec` merges into the pod spec per field,
  and `spec` into the workload's `spec` (the author wins, then the earlier
  hook). `spec` may not set `selector`, `template`, or `jobTemplate`,
  because the selector check runs before the hooks. `marks` stay on the
  sealed workload under the hook's name (`_build.hookMarks`). `ctx` carries
  the workload's resolved `availability`, its `replicasPerDomain`, and its
  `surge`.
- `instanceProcessors`: `{ resources, warnings }`, after the parts fixpoint.
  `ctx.marksOf r` returns the marks the interceptor of the same name left on
  `r`.
- `clusterProcessors`: `{ resources, checks, warnings }`, at aggregation.
  `checks` are forced before the cluster result returns. `ctx.resources` holds
  every resource of the build, and `ctx.instances` holds the namespace, name,
  and `out` of every active instance that is not an import.

A hook builds objects only through `ctx.emit`, which writes
`kix.run/derived-by` with the hook's name. The package builders refuse that
annotation. A hook may read `workloadInput` and settled outer data, and must
not force the resource under construction.

**Cluster checks.** The owner of an option checks it. The files in
`eval/checks/` and the inline checks in `buildCluster` check core options:
instances, pins, `deps`, `ref`, `extraDeps`, roles, namespaces,
`cluster.factBehavior`, `holdsData`, shared objects, and `k8sVersion`. They
stay in core and `buildCluster` runs them. A plugin checks its own options
in the `checks` of its `clusterProcessors` hook. A check whose failure would
make later evaluation fail or mislead, such as a pin or `ref` naming no
instance, a wrong `deps` key, a role binding, or a malformed option, throws
from the ordered `checks` list, so the user sees the cause first. Plugin
checks run in that list after the core ones. A check of a cluster that
otherwise builds, such as quotas, Pod Security, `holdsData`, shared objects,
the cross-resource and scorecard findings, or `k8sVersion`, returns failed
assertions, and one error lists them all.

**Cloud identity stays in the builders.** The per-cloud part lives in the
provider of the `cloudIdentity` role. `render` and `forPod` in
`vocab/cloud-identity.nix` turn it into generic facts that `sealWith` and the
workload builders apply: ServiceAccount annotations, pod labels, a restart
stamp, and credential egress. `workloadInterceptors` changes only the pod
spec and the workload spec. The builders add the pod labels before
`checkSelectorSubset`, and the interceptors run after it, so an interceptor
that set labels could break the selector unchecked. The egress reaches the netpol interceptor as
`ctx.cloudIdentityEgress`, and one hook cannot pass data to another.

**Custom resource metrics.** The plugin `custom-resource-metrics` reads the
ready condition of each custom resource from its `kix.run/readiness`
annotation, so the deploy and the metric follow one declaration. An instance
asks for the configuration by publishing `out.customResourceMetrics`, which
names the ConfigMap, its key, and the ServiceAccount to grant. Its `entries`
hold the user's own metrics, which the plugin joins with its entry of the same
kind, because kube-state-metrics keeps one entry for each kind and version. The
kube-state-metrics package cannot build that ConfigMap itself, because its
content depends on every instance and would change the package's identity with
each new kind. The pod names it with `kix.untrackedRef`, and the audit rule
`architecture.noUntrackedReferences` skips names that a cluster processor
created.

**Roles.** `meta.roles` claims a role from the closed list in `eval/roles.nix`
(`dns`, `network-policy-enforcer`, `cloudIdentity`, and others). A role name is
also a dependency alias, and `findRoleProvider` (`eval/roles.nix`) finds the
one provider. The cluster's DNS is the `dns` role's provider, never an
instance named `dns`.

**Contracts.** `kix/contracts/` holds what a provider publishes in `out` and
what a consumer may read, each file built by `mkContract`
(`vocab/contract.nix`). The file name is the name under `kix.contracts`.

**`surface.nix` audiences.** Adding a helper means adding its name there,
with the sets that offer it.

**Stability levels.** Packages, contracts, and modules are stable or
experimental by folder (`core/levels.nix`). A stable package reads only stable
contracts, which the test `levels-stable-packages-read-stable-contracts`
checks.

## Dependency resolution

`eval/resolve.nix` binds each argument of a package's `build` like a DNS
lookup, from a static index, so resolution never forces the target instance.
Its header gives the order of the rules.

## Failures and warnings

An error a person must fix and a warning are one record,
`{ id; rule; instance; package; object; option; dependency; clusterOption; message; fix; }`,
built by `core/error.nix`. A package raises errors through `scope.fail`, a
helper without a scope through `kix.fail`, and a check through a failed
assertion. A thrown error ends with one line `kix-error/1 {json}`, which the
CLI reads (`cli/kix-core/src/eval/library_record.rs`), so change the two
together.

- `rule` names the finding. `rules/registry.nix` owns every name and its
  level, and `ruleProblem` refuses an unknown one. A package may declare its
  own warning names (`core/package-warnings.nix`).
- `id` is a change id, set only on the refusal of a removed or renamed form,
  never in the message. `scripts/change_records` finds it in the source.
- Warnings come back through return values (a package's `warnings`,
  `_warnings` on a resource, a hook's `warnings`), never `builtins.trace`.
  `eval/cluster.nix` passes every warning through `scorecard.resolveWarnings`
  and writes the rest to `kix-warnings.json`.
- `scorecard.resolve` (`scorecard.nix`) is the one function that decides the
  level a cluster reports for a finding. A finding at `error` becomes a failed
  assertion.
- Cross-resource checks (`eval/validate.nix`) return `{ rule; message; fix; id; }`
  with `rule = "validation.<name>"`.

## File index

### Root

| File | Owns |
|---|---|
| `default.nix` | The library a cluster definition reads, and YAML emission (`mkManifests`). |
| `surface.nix` | Which `kix` set offers each name. |
| `modules.nix` | The cluster option schema, the `hooks.*` options, the availability options, and the plugin imports. |
| `mkFlake.nix` | Flake outputs per cluster, the `kix` and `nix` builders, and the `[versions]` table of `kix.toml`. |
| `meta.nix` | Package metadata: peeking, `servesCluster`, aliases, `instanceVersion`, and the diagnostic collectors. |
| `scorecard.nix` | Finding levels, acceptances, exceptions, and the scorecard report. |
| `helm.nix`, `helm-dag.nix` | Chart import entry, and ordering inside a chart. |
| `library-version.nix` | The library's version, read from `cli/Cargo.toml`. |
| `env.nix` | `mkEnv`, instance sets under environment namespaces. |
| `flavors/` | The built-in flavors and the platform imports they add. |
| `rules/` | `registry.nix` (every finding name) and the scorecard rule sets. |
| `tests/` | The evaluation regression suite. |

### `core/`

| File | Owns |
|---|---|
| `resource.nix` | `mkResource`: sealing, `kix.run/depends-on`, `out`, the two hashes, facts at the seal, import markers. |
| `activation.nix` | `mkPackageInstance` and `mkActivation`. |
| `facts.nix` | Typed fact tokens in string context. |
| `markers.nix` | Inert context markers (`kix.untrackedRef`, `kix.providedLoadBalancerClass`, and the marker on RBAC resource names that come from upstream). |
| `kind-decl.nix` | `declareKind`, the one validation of a custom kind, and the builders for its resources. |
| `kind-facts.nix` | Fixed fields and data-holding of built-in kinds (`kix.run/fixed-fields`). |
| `workload-kinds.nix` | The table of pod-creating kinds and the lists drawn from it. |
| `pod-spec.nix` | Reading a pod template and the objects a pod spec names. |
| `label-selector.nix` | The Kubernetes label selector matcher. |
| `normalize.nix` | Null collapsing and `kix.keep`. |
| `annotations.nix` | Every `kix.run/*` key (paired with `cli/kix-core/src/manifest/keys.rs`). |
| `error.nix` | The error and warning record. |
| `package.nix` | What a package value may be, and the one way to call it. |
| `package-warnings.nix` | Warning names a package declares. |
| `levels.nix` | Stable and experimental sets. |
| `availability.nix` | Availability levels, ceilings, failure domains, the per-domain limits (`spreadConstraints`), the placement check (`separationProblems`, `operandProblems`), and `replicasPerDomain` and `surge`. |
| `default-limits.nix` | The values of `cluster.defaultLimits`. |
| `dns-peers.nix` | The DNS peers network policy allows. |
| `kubernetes.nix` | The Kubernetes versions this release supports. |
| `version.nix` | Version grammar and comparison. |
| `util.nix` | Small value helpers. |
| `api-groups.json` | Built-in API groups and the CRD groups Kix knows (matched by the CLI). |
| `rbac-resources.nix` | The resource names each built-in API group has, read from `rbac-resources.json`, which `scripts/k8s-rbac-resources.py` writes from Kubernetes API discovery. |

### `vocab/`

| File | Owns |
|---|---|
| `default.nix` | The only file that gathers the vocab into the package `kix` set. |
| `contract.nix` | `mkContract` and `credentialsField`. |
| `expose.nix` | `kix.expose`, `ingress`, `httpRoute`. |
| `mounts.nix`, `container-env.nix`, `args.nix`, `merge-guarded.nix`, `reservations.nix` | Workload fragments and the guarded merges of user overrides. |
| `options.nix` | `kix.options.*`. |
| `health-check.nix`, `monitor.nix`, `webhook-check.nix` | `kix.healthCheck`, `kix.monitor`, `kix.alerts`, `kix.webhookCheck`. The images that they run are in `images/pins.json`, which `.github/workflows/bump-library-images.yml` updates once a week. |
| `cloud-identity.nix`, `cloud-identity-mechanisms.nix` | `kix.cloudIdentity` and the mechanisms that deliver it. |
| `image.nix`, `pins.nix` | `kix.image` and committed pin files. |
| `secret-keys.nix`, `operand-policy.nix`, `endpoints.nix`, `checksums.nix`, `login-secrets.nix` | Helpers that packages and contracts share. |
| `service.nix`, `keys.nix` | `kix.port`, `kix.service`, `kix.keys`. |
| `quantity.nix`, `usage.nix`, `durations.nix` | Quantities, quota use, Prometheus durations. |
| `storage-class.nix`, `snapshot-class.nix`, `toleration.nix` | Option types for those objects. |
| `rbac.nix`, `crd.nix`, `fragments.nix` | RBAC and CRD builders (with `scope.rbac.vendored`), and cluster fragment merging. |

### `scope/`

| File | Owns |
|---|---|
| `default.nix` | `mkScope`: the `scope` a package receives, and the hook emitters. |
| `builders.nix` | Every builder, `sealWith`, and the workload pipeline. |
| `validators.nix` | Checks on one object's fields. |
| `labels.nix` | Standard labels. |

### `eval/`

| File | Owns |
|---|---|
| `default.nix` | Wiring of the eval files into `buildCluster`. |
| `cluster.nix` | `buildCluster`: the passes, hooks, diagnostics, and Activation. |
| `checks/` | The cluster checks, one file each. |
| `dependency-checks.nix` | `checkDependency`: `deps.<arg>.instanceOf` and `deps.<arg>.contract`. |
| `instance.nix` | `packageInputs` and `evaluateInstance`. |
| `resolve.nix` | The resolution index, `resolveArg`, phase 1, config injections. |
| `auto.nix` | Auto-instantiation. |
| `import.nix` | `kix.mkImport` and import instances. |
| `roles.nix` | The role registry, the roles index, `findRoleProvider`, the `cluster.roles` binding checks, and the annotation domain index. |
| `hooks.nix` | Hook collection. |
| `edges.nix` | Edge analysis on facts. |
| `availability.nix` | The core availability checks, including the per-domain limit, zone fit, and surge. |
| `validate.nix`, `validate-crds.nix`, `validate-keys.nix`, `validate-rbac.nix`, `validate-schema.nix` | The numbered cross-resource checks. `validate-schema.nix` compares custom resources with the schemas of the CRDs in the build. `validate-rbac.nix` checks the resource names of every role, and warns instead of failing for names that come from upstream. |
| `pod-security.nix`, `approvals.nix` | Pod Security levels and the controls an instance's approvals cover. |
| `quota.nix` | The least use of a namespace's quotas. |
| `options.nix`, `package-options.nix` | The package option contract. |
| `instance-pins.nix` | Applying `kix.pins` per instance, and listing what sets each image option (`imageSources`). A pinned instance's options are evaluated a second time without its pins, to give the `default` of each. |
| `consumers.nix` | Platform and consumer clusters. |
| `namespace.nix`, `view.nix`, `helpers.nix` | Namespace objects, instance views, and shared helpers. |

### `helm/` and `plugins/`

| File | Owns |
|---|---|
| `helm/render.nix` | The two Helm routes. |
| `helm/import-chart.nix` | `importChart` and `importChartCrds`. |
| `helm/wrap.nix` | `wrapChartObject`, the one wrapper for a chart object. |
| `helm/kinds.nix` | The `kinds` argument and the `crds` handles. |
| `helm/checks.nix` | The `accept` and `needs` arguments. |
| `helm/collection.nix` | The collection `importChart` returns. |
| `plugins/netpol/module.nix` | `networkPolicy.*` options, the netpol hooks, and the one enforcer lookup, published through `networkPolicyEnforcer.*`. |
| `plugins/netpol/derive.nix` | Policies from edges. |
| `plugins/netpol/scrape.nix` | Policies for scrape paths. |
| `plugins/netpol/interface.nix` | The enforcer contract (`out.netpol`). |
| `plugins/netpol/standard.nix`, `widening.nix` | The standard NetworkPolicy enforcer, and where it allows more than Cilium. |
| `plugins/netpol/public-ranges.nix` | The address ranges behind `to = "internet"`, for both enforcers. |
| `plugins/availability/module.nix` | Derived topology spread, the Deployment rollout strategy, and PodDisruptionBudgets. |
| `plugins/custom-resource-metrics/module.nix` | The kube-state-metrics configuration behind `kix_custom_resource_ready`, and the ClusterRole to read the kinds it lists. |

### Outside `kix/lib`

| File | Owns |
|---|---|
| `kix/contracts/default.nix` | `kix.contracts`, one file per contract under `stable/` and `experimental/`. |
| `kix/packages/default.nix`, `by-level.nix` | The package set a cluster receives, and the two levels apart. |
| `kix/modules/default.nix` | `kix.modules`. |

## When editing kix/lib

- `core/` changes touch the CLI contract (the Activation closure, the
  `depends-on` format, `PackageInstance` fields). Coordinate with `cli/`.
- `core/annotations.nix` and `cli/kix-core/src/manifest/keys.rs` move
  together. Retiring a domain needs an entry in `cli/kix/src/legacy_domain/`.
- A change to the authoring surface (scope builders, vocab, contracts,
  resolution) updates `docs/src/content/docs/reference/` and the
  `kix-migration` skill.
- A refactor keeps the homelab-kind manifests byte-identical
  (`./scripts/kix-manifests.sh . homelab-kind`). Ship intended output changes
  separately.
- Keep this map short. A fact about one file goes in that file's header.
