---
name: package-authoring
description: Write a new Kix package from upstream software, or rework one substantially, so that it meets the Kix principles before anyone reviews it. Use this skill when the user says "write a package", "add a package for <software>", "package <upstream>", "port <chart> to a native package", or asks how to start a package. It fixes the order of the design decisions, says what to read in the upstream source and which decision each fact settles, and gives the verification and handover steps. The package-review skill is the checklist that runs afterwards; this skill does not repeat it.
---

# Package authoring

This skill covers the work before and during writing. The `package-review`
skill (`.claude/skills/package-review/SKILL.md`) is the checklist that runs
afterwards; run it before opening a pull request. Item IDs below (W8, D30,
...) are its items. Principles are `P<n>` in `PRINCIPLES.md`. `CLAUDE.md`
makes keeping this file current part of changing the package conventions.

## What to read, and when

| Need | Read |
|---|---|
| The values a package is judged against | `PRINCIPLES.md`; `docs/src/content/docs/concepts/packages-and-clusters.mdx`; `docs/src/content/docs/concepts/availability-levels.mdx` |
| The package file contract and option contract | `docs/src/content/docs/reference/package-anatomy.mdx`; `docs/src/content/docs/reference/resources-and-out.mdx`; `.claude/skills/kix-migration/SKILL.md` "Package Anatomy" and "Package Meta" |
| Second implementation of an alias, facades, operator stacks | kix-migration "Two Implementations, One Alias" and "Operator-Managed Stacks"; `.claude/skills/kix-migration/MULTI_COMPONENT.md`, `STORAGE.md`, and `SECRETS.md` |
| CRDs and operator RBAC | `.claude/skills/crd-vendoring/SKILL.md`; `docs/src/content/docs/reference/secrets-crds-and-rbac.mdx` |
| Any prose, including comments and the header | `CLAUDE.prose.md`, `CLAUDE.md` "Code comments" |
| Logging what you notice and do not fix | `CLAUDE.housekeeping.md` |
| Moving a package to a newer upstream version | "Upgrading the version a package pins" at the end of this file |

Read `PRINCIPLES.md`, the package-review checklist headings, and the closest
reference package in full before writing; open the rest when a decision
needs it. Starting points by shape: a web application on PostgreSQL,
metabase; the same with URL-shaped credentials, vaultwarden; an application
on PostgreSQL and a ClickHouse facade with migrations in an init container,
plausible; a server with a per-consumer facade, clickhouse and
clickhouse-database; an operator and its kinds, cnpg-operator and
cnpg-cluster.

Where reference documentation disagrees with `kix/lib/` or a reference
package in the pattern table below, the code wins.

## Setup

- One git worktree per package, outside the checkout (`../kix-wt/<name>`).
  If one exists, check `git -C <path> status` and its log; reuse it when it
  holds no work, and rebase it on `origin/main` before the review, or the
  reviewer's diff against `origin/main` shows main's newer commits reversed.
- `git add` every new file before the first evaluation. The git fetcher skips
  untracked files, so an unadded package or `crds/*.json` does not exist.
- `CLAUDE.md` "Build caches and disk" and "Git hygiene" apply: no `path:`
  flakeref, check free space before a build, no blind stash pop, and no
  `Co-Authored-By` trailer.

## The decision sequence

Settle these before writing the build, in this order. Each decision is
stated in terms of the earlier ones, so a late change to an earlier one
rewrites the later ones.

| # | Decision | What it fixes | A late change costs |
|---|---|---|---|
| 1 | Shape and boundary | tier, stable or experimental, one package or several, facade or not, CRD route | a restart (L4, I9, C1) |
| 2 | Upstream research | the facts every later decision is derived from | every decision made on a guess |
| 3 | Availability | the `pick` table per workload, ceilings and their evidence, strategy | every builder and the header (W1, W4, O19) |
| 4 | Contracts consumed, provider fixes | build args, the contract holding each, what providers must add | every consumer wire and the `out` shape (D5, D30) |
| 5 | Contract provided | `out`, alias, `meta.scope`, `meta.lifecycle`, `onePerCluster` | every consumer written against it (D9, D25, M6) |
| 6 | Secrets | purpose-named secret deps, keys, how the program reads them, rollout | options, env, args guard, and fixtures at once (S1, S2) |
| 7 | Escape hatches and locks | which hatches exist and what each may not touch | a re-read of the whole wiring (E3, E6, E8) |
| 8 | Option surface | which upstream knobs are typed, required inputs, refused combinations | descriptions, docs, fixtures, and tests (O6, O7, O9) |
| 9 | Monitoring and alerts | metrics wiring, the failure modes that become alerts | the rules test and the header |

### 1. Shape and boundary

- Tier (`docs/src/content/docs/concepts/helm-integration.mdx` `#evaluating-helm-charts-at-build-time`, `docs/src/content/docs/reference/helm-and-imports.mdx`): a package with consumers is native (tier 3).
  `importChart` (tier 2) is for a chart whose values you only lock and pass
  through; once the package reads or computes a field inside the chart, go
  native. A chart's singleton default, hooks, and release-name prefixing are
  not evidence of anything (L6, E11, W22).
- Level: stable or experimental. A new package starts in
  `kix/packages/experimental/<pkg>/` unless the maintainer says otherwise,
  and a cluster names it `packages.experimental.<pkg>`. An experimental
  package may break in any release. A stable package
  (`kix/packages/stable/<pkg>/`) breaks only in a minor release and reads
  only stable contracts. An experimental package may read
  `kix.contracts.experimental.<name>` too, and may share a stable package's
  name as a rework of it. No package is named `stable` or `experimental`.
  The package graduates when its folder moves to `stable/`, which changes
  `spec.package` on its PackageInstance records and nothing else. This skill
  writes paths as `kix/packages/experimental/<pkg>`. Read `stable` there for
  a stable package.
- One package per upstream unit. A multi-component application stays one
  package (`docs/src/content/docs/concepts/packages-and-clusters.mdx` `#packages-versus-instances`). A component other packages would
  reuse becomes a dependency instead.
- An operator and the kinds it serves are separate packages (`cnpg-operator`,
  `cnpg-cluster`). A server that hands consumers their own database or user
  adds a facade (`cnpg-database`, `clickhouse-database`); consumers depend on
  the facade, never the server (D5).
- A second implementation of an existing alias answers the existing contract
  unchanged. A field it cannot honour means a different alias, not a `null`
  (`discussions/148_clickhouse_packages_plan.md:39`).
- CRDs: vendor or `mkCRDRef` markers (crd-vendoring skill §1). An operator
  with admission webhooks lists a Job that
  proves they answer in `crRequires` on every `scope.mkCRD` or `scope.mkCRDRef` call for the kinds those
  webhooks admit (C21). `kix.webhookCheck` builds the Job when the package vendors the CRDs and every
  webhook has `failurePolicy: Fail`. Every CRD declaration
  must set `holdsData` (omitting it fails the build with `[K0951]`): use `true` when deleting a custom
  resource loses data stored nowhere else (such as a database, storage pool, or volume), and `false`
  otherwise (C24). Check what the operator's delete handler removes, and use `true` if you cannot tell.
  When the resource spec determines whether data is lost (such as a `deletionPolicy`), set `holdsData`
  to a function `cr: bool`. A stateful package fails to build if it renders a custom resource with
  `scope.mkResource` instead of `scope.mkCR`. If a CRD validation rule or admission webhook rejects
  updates to a field, or the controller deletes the resource when a field changes, list that field in
  `replaceOnChange` so Kix deletes and recreates the resource instead of updating it in place (C28).
  For custom resource kinds in a Helm chart, set `holdsData` and `replaceOnChange` under `kinds.<Kind>`
  on `scope.helm.importChart` or `kix.helmChart`.
  Every `scope.mkCRD` and `scope.mkCRDRef` declaration must also set
  `controller` (omitting it fails the build with `[K2788]`): pass the workload
  that reconciles or reads the kind (usually `self.operator`), or `null` when
  no workload in the cluster handles it or another package runs the controller
  (C27). Kix then creates custom resources after the controller is ready,
  deletes them before the controller, and names the controller if a delete gets
  stuck.
- Admission webhooks: Kix applies webhook configurations in `requires` order,
  so the package sets the order. When the operator does not read or patch its
  webhook configuration at startup, the configuration `requires` the workload
  that serves it, so the API server never calls a webhook whose pods are not
  ready. When it does (it writes its certificate into `caBundle` at startup,
  as CloudNativePG does), the workload requires the configuration, and every
  CRD declaration lists a webhook-check Job in `crRequires` (`cnpg-operator`,
  C21). Either way, the deploy's dry run treats an unreachable webhook as not
  checked only when the deploy writes the webhook's Service or another object
  of the package; otherwise the deploy stops before it writes anything (C26).

### 2. Upstream research

Read at the pinned release, in source, not in the chart. Each fact settles a
named decision; record the fact and its upstream path in the pull request.

| Upstream source | Extract | Settles |
|---|---|---|
| Runtime config loader (`config/runtime.exs`, `settings.py`, `config.go`) | every variable, which are required, which are URL-shaped credentials, which are credentials a user would set (API keys, SMTP passwords), which need a restart, and the branch each `raise` sits in (one adapter, one mode) | option set and types (step 8); what comes from a dep's `out`; `keyRef` per variable or `$(VAR)` expansion into an owned URL, with its escaping limit (step 6); the credential names `env` refuses as literal strings (step 7); refusals scoped to the branch that raises |
| Config sources besides the environment (a config directory read before env, `_FILE` twins, a config file path variable) | every path that can override a variable the package owns | owned names (E8): own the directory or path variable too |
| Dockerfile and entrypoint | `USER`, uid, writable paths, `$HOME`, start command, whether the entrypoint migrates, what the runtime listens on by default (Erlang distribution, JMX, debug ports) | numeric `runAsUser`, emptyDir mounts (W12), `enableServiceLinks` (W16), init container or Job, variables that close default listeners (W18) |
| Upstream's own deployment files (compose file, systemd unit, install script) | `ulimits`, `sysctls`, tmpfs mounts, the exact start and migrate commands | runtime limits the image does not state: a BEAM or JVM sized from `nofile` needs an env cap (`ERL_MAX_PORTS`), or the pod is OOM-killed at start on a runtime whose limit is the kernel maximum |
| Migrations, data migrations, and startup queries | `CREATE EXTENSION`; every privilege the statements need on the provider's pinned version, including global objects (`CREATE OR REPLACE` needs DROP too) and reads of system catalogs; `CREATE DATABASE` steps a facade makes unnecessary; advisory locks; whether two pods may migrate at once; engine or table types that only work on one topology | injected extensions or privileges (step 4), Recreate or RollingUpdate (W8), a replica ceiling, a refusal of a provider topology |
| Outbound calls (HTTP clients, mailers, updaters, favicon or geo downloads) | each destination and port, whether it is required or cosmetic | egress under default-deny: a static intent, a policy built from config (pattern table, "Config-derived egress"), or a header line naming what stays unreachable |
| Health endpoints | what each endpoint checks; whether liveness dials a dependency | probes (W13), startup deadline (W14) |
| Metrics | port, whether on the public port, auth, the flag that enables them | `kix.monitor` wiring (Mo11, Mo12) |
| Clustering and HA, in source | in-memory state, sessions, caches, job queues, leader election, peer discovery, cron singletons | the `pick` table and any ceiling (step 3) |
| Monitoring material and failure reports | shipped rules or mixins, outage threads | alerts (step 9) |
| Admission webhook configurations (chart templates, `config/webhook/`, the controller's startup code) | whether the controller reads or patches its own configuration at startup (certificate injection into `caBundle`), and whether it fails to start without it | which object requires which, and whether CRD handles need a check Job (C21, C26) |
| CRDs (chart `crds/`, `config/crd/bases/`, release bundle) | public URL at the tag, conversion webhooks, condition types and which of them the controller sets for a spec it rejects and does not revisit, which status field holds the generation the controller has acted on and whether `status.observedGeneration` means that, whether a spec change can wait for a restart of the running workload, what the operator deletes with each custom resource (its volumes, its backup files) | `crds/sources.txt`, readiness (C5), its `failed` list (C6a), its `observedGeneration` and `pendingRestart` (C6b), `holdsData` (C24) |
| Kubernetes client calls, for a program that calls the API with RBAC not vendored from upstream (crd-vendoring covers vendored roles) | every call (list, get, watch, create, update, patch, delete, deletecollection) on every resource and subresource (`pods/log`, `<kind>/status`), at startup and in every code path | the Role, built with `scope.rbac`: one rule per call, nothing extra (C10, C23); Kix rejects unknown built-in resource and subresource names in every `Role` and `ClusterRole` with `[K5209]`; load vendored roles with `scope.rbac.vendored` |

"Does it run replicated, and what does it need for that?" is a mandatory
question, answered from source, not from the chart's default.

Collect a whole class at once rather than meeting it one deploy at a time:
`grep -rhoE "system\.[a-z_]+"` over the source and migrations for catalog
reads, every `CREATE`, `DROP`, or `GRANT` of an object outside the app's
database, every `System.get_env`/`os.environ` name.

Worked example, Plausible CE (`kix/packages/experimental/plausible`):
`config/runtime.exs` takes `DATABASE_URL` and `CLICKHOUSE_DATABASE_URL` as
URLs, so the credentials are `$(VAR)` expansions into owned variables. It
reads every setting from a file in `CONFIG_DIR` before the environment, so
the package owns `CONFIG_DIR`. The ClickHouse migrations run `CREATE OR
REPLACE FUNCTION` and read four system tables, which ClickHouse 26.3 guards
with grants: a provider gap, fixed by a `grants` option on
clickhouse-database that the consumer injects. They also create plain
`MergeTree` tables on a fresh install, and switch to replicated tables only
once the tables already are, which no provider can fix. The consumer runs
the migrations on one replica (the contract's `replicaHosts`) and a second
init container converts the tables and creates them on the other replicas
(`plausible/replicate.py`). Not every upstream fact becomes a provider fix,
and a single-server assumption in an upstream's schema is a step for the
package to add before it is a reason for a ceiling.
The image's Erlang distribution listens on every interface with a cookie
shared by every copy of the image, so the package sets
`RELEASE_DISTRIBUTION=none`. The compose file's `nofile` limit is why it
sets `ERL_MAX_PORTS`; kind found that one.

### 3. Availability

The package honours the cluster's level. If the cluster asks for `zone`, the
package runs replicated at `zone`, and so do its dependencies. A singleton
is a finding from the upstream source, not a default.

1. Name `availability` in the package function (the lib passes only named
   arguments) and start from replicated:
   `kix.availability.pick availability { none = 1; pod = 2; node = 2; zone = 2; }`.
   Quorum systems use odd counts (rabbitmq-cluster); leader-elected
   controllers follow W6. Two copies survive the loss of one pod, node, or
   zone, provided they are spread across it, so `zone` needs no more than
   `node`; a quorum (Keeper, etcd, RabbitMQ) is the exception, with three,
   one per zone at `zone`. At `zone`, check that the replicas really are
   spread across zones (item 6 for operator-placed pods); the count does
   not spread them. At `node` and `zone`, an evicted replica stays `Pending`
   until a node or zone with no other replica of that workload has room,
   rather than doubling up on a surviving node or zone.
2. Check in source: shared in-memory state and whether a dependency (Postgres,
   Valkey) replaces it; leader election or an HA flag; migrations that are not
   concurrent-safe (then Recreate, `keycloak#Recreate`, in the form the pattern
   table explains); session affinity (a
   Service setting, not a ceiling); cron or queue singletons (a ceiling on that
   workload only, or upstream's "run the scheduler in one pod" flag); one RWO
   volume as the state (`immich#ReadWriteOnce`); one owner of an OS resource,
   such as a network interface. For each piece of in-memory state, also note what a
   restart loses (sessions, buffered events), since Recreate and a singleton
   make every deploy a restart; the header's `Limits:` says it.
3. If it replicates with configuration, configure it (`keycloak#jdbc-ping`).
4. A ceiling needs evidence from upstream source, in the comment beside it
   and in the header's `Limits:` line (`grafana#max`; `tempo#max`). A
   program-wide limit is `meta.availability.max = "none";`; a limit that
   depends on config, wiring, or one workload is `availability.max` on that
   builder (pattern table, "Ceilings"). Both accept an optional `reason`
   string explaining why the software cannot run at a higher level. Kix
   includes `reason` when it warns that availability was capped or rejects
   more than one replica under `"none"`. W4 and W5 cover the
   singleton form: a literal `replicas = 1` under the `none` ceiling.
5. Load-serving workloads: O19 (the option form is the pattern table's
   "`pick`" row). Strategy: W8. Deployments at `node` or `zone` must not
   surge: leave `spec.strategy` unset (so Kix sets `maxSurge = 0`) or use
   `Recreate`. Set `surge = { reason; }` only when new pods must start before
   old pods stop. Workloads that scale with load past the node or zone count
   set `replicasPerDomain = { count; reason; }` (W24).
6. Operator-placed operands map the level into the CR (`instances`,
   `podDistribution`) and use `kix.availability.spreadConstraints` where the
   CR takes a spread list (`cnpg-cluster#spreadConstraints`); never write raw anti-affinity (W2).
   Never use soft spread (`ScheduleAnyway`) or preferred anti-affinity on a
   quorum workload: rely on Kix's derived spread, or pass
   `kix.availability.spreadConstraints` in the operand's pod template (with
   `kind = "Deployment"` when the operator creates a Deployment). Then validate
   the CR's final values (after `extraSpec` and other overrides) with
   `kix.availability.operandProblems` and pass any returned errors to `scope.fail`,
   so overrides that loosen spread constraints, enable surge rollouts, or exceed
   zone capacity fail the build just as Kix-rendered workloads do.
   At `node` and `zone`, custom placement on a Kix-rendered workload must enforce
   the same per-domain limit (`[K3077]`), and autoscaled workloads must leave
   `spec.replicas` unset (`[K4298]`) and, at `zone`, a maximum the declared zones
   can hold (`[K3184]`). Spread selectors may match only labels
   guaranteed by the workload's `spec.selector`; pass the operator's pod selector
   labels as `podLabels` to `operandProblems`. Multiple replicas at `node` or
   `zone` cannot share a single-node PersistentVolumeClaim (`[K3658]`): use
   `ReadWriteMany` (or `ReadOnlyMany`), run 1 replica with `availability.max = "none"`
   and `reason`, or use `volumeClaimTemplates`. Any ceiling below `node` or `zone`
   on a multi-replica workload requires `reason` (`[K6847]`), workloads with a
   `none` ceiling cannot be autoscaled (`[K7504]`), and standalone multi-pod
   ReplicaSets or ReplicationControllers fail at `node` and `zone` (`[K9137]`).
7. Dependencies resolve their own level from the cluster default
   (`kix/lib/eval/instance.nix:86-98`); no consumer channel raises a
   provider's level. So check the mapping of each provider the package can
   run on. A provider that caps at `none` without evidence, or a new provider
   with no mapping, is fixed in the same change (step 4); a provider the
   package refuses goes to housekeeping instead. A consumer whose
   availability depends on the provider's says so in its header.

Lib: levels and `pick` in `kix/lib/core/availability.nix:26, 69`; `resolve`
caps at the package ceiling with a warning (`:739, 853`); the per-node or
per-zone limit is `spreadConstraints` (`:390`), the placement check
`separationProblems` (`:492`), and its operator form `operandProblems`
(`:628`); builder ceilings in
`kix/lib/scope/builders.nix:653-876, 879-924` (`sealWorkload`, `workloadCeilingOf`). Instance and cluster evaluation
warn on a one-replica root workload at `node` and above, fail on
`replicas > 1` when the workload's ceiling is `none`, and reject invalid
`replicasPerDomain`, placement, autoscaled-count, shared-claim, zone-fit, and surge settings (`kix/lib/eval/availability.nix:92-350, 351-366, 380-410, 444-615`).
The plugin derives spread constraints, a no-surge Deployment strategy, and a PDB for workloads with
`replicas > 1` (or unset `spec.replicas` at `node` and `zone`)
(`kix/lib/plugins/availability/module.nix`). `every-package-evaluates`
runs each package's defaults at `none` and `zone`, so a level-dependent bug in
the defaults fails there.

### 4. Contracts consumed, and fixing the provider

- Choose by alias and contract, never by package (P10, P13). Contracts
  (`kix/contracts/stable/`, one file per name under `kix.contracts`):
  `kix.contracts.postgresDatabase`, `oidc`, `oidcProvider`, `otlpEndpoint`,
  `redis` (taken as the `redis` dependency), `clickhouse`, `s3Bucket`, `mongodbDatabase`, `mysqlDatabase`, `kafka`, and `smtp`; `gateway` is held by `kix.expose`, not by
  the package. A login always travels in the provider's `out.credentials`
  (`credentialsField` in `kix/lib/vocab/contract.nix`), never in a second dependency: a
  provider Kix runs publishes its own Secret, and an outside service is a
  `kix.mkImport` in the consumer's namespace with `credentials =
  ref.<ns>.<secret>`. An application that sends mail takes `smtp ? null`
  and maps `kix.contracts.smtp.helpers.settings` onto its own settings (vaultwarden,
  grafana, plausible, immich); one that keeps mail settings elsewhere calls
  `kix.contracts.smtp.helpers.server` for the egress only (keycloak). One that signs users in takes `oidc ? null` and calls
  `kix.contracts.oidc.helpers.client` (grafana, harbor, immich). If a package
  takes an `smtp` or `oidc` dependency under another name, pass `arg = "<name>"`
  to the helper so errors report that dependency name.
  A contract's own functions sit under its `helpers`, and its option schema
  under `options` (`options.oidc = kix.contracts.oidc.options { ... }`,
  `options.mail = kix.contracts.smtp.options`). Consumers hold the
  dependency with `deps.<x>.contract`, providers pass `root.out` through `check`
  (D30; pattern table, "Contracts").
- A contract that more than one package shares is a file in
  `kix/contracts/`: `stable/<name>.nix`, or `experimental/<name>.nix` for one
  that may still change in any release (read as
  `kix.contracts.experimental.<name>`, by experimental packages only). The
  file name is the name under `kix.contracts`, and the folder listing builds
  the set, so no list needs editing. The file is a function
  `{ lib, mkContract, credentialsField, ... }:` that returns the
  result of `mkContract { name; alias; fields; remedyNoun ? ; extraProblems ? ;
  helpers ? { }; options ? null; }`. Every contract then has the same parts:
  `name`, `alias`, `fields`, `problems`, `check`, `assertions`, `require`,
  `requireAs`, `helpers`, and `options`. A field without `required` is required. Set
  `required = false` and `providerMayOmit = true` when a provider may not know a
  field's value and may omit it from `root.out`; omitting the field means
  "unknown", which is distinct from `null`. The
  contract's own functions go under `helpers`
  (`kix/contracts/stable/redis.nix`).
- A package that renames a dependency sets `deps.<arg>.renamedFrom = { name
  = "<old name>"; id = "K1234"; }`, with the id of the `error` change
  record; a package outside Kix leaves `id` out. Setting `deps.<old name>` then
  fails with `[<id>]` (or `[K3646]` when `id` is unset) and names `<arg>`,
  and when no instance anywhere answers `<arg>`, the "no matching instance"
  error names `<old name>` and includes `[<id>]` when `id` is set
  (`checkDepsKeys` and
  `resolveArg` in `kix/lib/eval/resolve.nix`).
- A consumer that reads an optional field (`username`, `extensions`, `tls`)
  handles its absence on a `kix.mkImport` stand-in
  (`kix/contracts/stable/postgresDatabase.nix:1-8`, D22), and acts on it where the
  program needs telling: `tls = true` means TLS in the connection settings
  (keycloak's `KC_DB_URL_PROPERTIES`, plausible's `sslmode=require`).
- A dependency that only one package can serve, such as an operator, is
  declared with `deps.<x>.instanceOf = { package; reads; }`. List every field
  of `out` that the package reads and that such an instance may lack, so that
  a wrong instance gets one clear error (`cnpg-cluster`, `kafka-user`).
- A facade with no contract file (clickhouse-database) is held through
  `deps.<x>.assertions` on the `out` fields the consumer needs
  (`clickhouse-logs#clickhouseDatabase.assertions`, `plausible#missingGrants`).
- Config the consumer injects (`deps.<x>.config`) is ignored by a
  `kix.mkImport` stand-in, so the consumer also asserts on the `out` field
  that reports the injected value (plausible checks `out.grants`).
- When the consumer needs a fact every provider can give, extend the contract
  and every provider, not the consumer. Precedent: `extensions`, injected
  through `deps.database.config.extensions`, forwarded by the facade, merged
  by name in cnpg-database (pattern table, "Config injection"). An injected
  option must be mergeable (a list or attrset), or the injection collides with
  the instance's own value.
- A package that requires PostgreSQL extensions sets `deps.database =
  kix.contracts.postgresDatabase.helpers.requestExtensions [ ... ]`, which
  sets `contract`, `config.extensions`, and `assertions`. Never set an exact `version`
  on a request (the database server chooses the installed version, and the
  request has no `version` option). When upstream requires specific extension
  versions, set `minVersion` (inclusive), `belowVersion` (exclusive), and
  `source` naming the upstream file that defines the range (see `vchord` in
  `immich`). Take the version range from upstream's migrations and startup
  checks rather than its installation docs.
- A package on MongoDB that needs roles beyond `readWrite` sets
  `deps.mongodbDatabase =
  kix.contracts.experimental.mongodbDatabase.helpers.requestRoles [ ... ]`
  with every role it needs. It also mounts the CA certificate from
  `helpers.caConfigMap` at `helpers.caDirectory`, and adds its `contentHash`
  as a checksum annotation (rocketchat).
- Fix the provider in the same change, with tests: a missing `out` field, a
  non-mergeable option, a privilege the facade cannot grant, a singleton
  default with no evidence. Test the provider with two same-named consumers
  in two namespaces; resources it puts in its own namespace collide when
  named by the instance alone. A privilege set is rarely complete from
  reading alone, so deploy on kind before settling the provider option's
  shape. Never re-derive a host, write a NetworkPolicy, or
  widen a privilege in the consumer. Some providers (the ClickHouse packages)
  are new, so a new consumer finding gaps in them is expected.
- Test a contract change three ways: `every-package-evaluates` (every provider
  and consumer re-evaluates); the contract's swap check (`clickhouse-swap`,
  `postgres-swap`, `gateway-swap`, `loki-swap`; `flake.nix:268, 303, 345,
  382`, fixtures under `clusters/test-*-swap/`); a lib unit test when a vocab
  file changed. A new
  consumer that reads fields which differ between implementations gets a swap
  fixture (`clusters/test-clickhouse-swap/consumer.nix`).

### 5. Contract provided

- Decide `out` before any resource exists: names, `fqdn`, ports, URL, operand
  selectors, `crds.<Kind>` handles, and builders only where they gate,
  default, or refuse (D9, D13). Every value that names a resource derives
  from `self.<part>.out.*` so it carries string context (D24).
- `meta.defaultAliases` when others consume it (M8); `meta.scope = "cluster"`
  when consumers in every namespace should find its one instance by name
  (an operator, an ingress controller, or an issuer) and it claims no role and
  no `onePerCluster` (M16); `meta.scope = "namespace"`
  when it hands consumers a Secret (S9); `meta.lifecycle = "stateful"` when it
  provides state others depend on (M6), and then every custom resource it
  renders is built with `scope.mkCR` from a declaration with `holdsData`; `meta.onePerCluster` only for a
  genuine one-per-cluster package (M9).
- Publish every `out` field at every toggle, null when off (D25).
- Publish `out.version = kix.image.version config.image;` when the package
  has a `meta.version` and an image the user can change (I11). Read the
  image of the main software, never a helper's (I12). The PackageInstance
  record, `kix plan`, and a consumer's `compatibleWith` check then report
  what the instance runs. Set `meta.version` to the default upstream release
  tag; Kix strips any leading `v` when reading `meta.version` (M2).
- When the package vendors CRDs or RBAC from `release`, add
  `kix.image.checkRelease` to `assertions` for every image tied to that
  release (C8).

### 6. Secrets

One purpose-named dep per credential, bound once through
`kix.contracts.secret.helpers.use` (S3, S4; `SECRETS.md`). Never a string or
path option for a credential, and never a Secret's name: the test
`secret-options-none-take-a-secret` (`kix/lib/tests/units/secret-options.nix`)
fails the build of the package set, for stable and experimental packages
alike. An option that only matches by name goes in
`kix/packages/not-secret.nix` with the reason. A package that needs the
value in a second namespace renders a copy only from `dep.out.sops`, and
otherwise references a Secret the site writes there. `kix.loginSecrets` does
both for the login of a user on a server (`stackgres-database#loginSecrets`).
The dependency is what lets the site choose between a
value in the build, a SOPS file, and a Secret an operator writes, and what
`cluster.secrets.accept` checks (S1, S16; `docs/src/content/docs/reference/cluster-configuration.mdx` `#clustercontainerd-clustermaintenance-and-clustersecretsaccept`). Configuration
the program reads from a Secret gets a non-Secret route or a dependency
beside the rendered Secret, which is classified `configuration` (S15;
alertmanager, victoria-metrics-alert). Discrete variables take
`keyRef` values; a URL-shaped credential takes `credentials.out.mkEnv` for the
parts and `$(VAR)` expansion in an owned variable. That leaves the password
unescaped inside the URL, so it is a `Limits:` line (`vaultwarden#unescaped`).
Rollout through `kix.checksums { <name> = <res>; }`, which skips null and a
`secret-ref`, or `reloader.out.withReloadOn` (S10). The
pattern table has each form.

### 7. Escape hatches and locks

- The hatch set is E1's.
- Derive the lock lists from the DI wiring, because they are the same list:
  every path, flag (all spellings), and variable the package computes from a
  dependency or option is locked through `kix.mergeGuarded`, `kix.mergeArgs`
  (declaring each owned flag once, with its value and reason, in `args`), and
  `kix.mergeEnv` owned groups (E3, E6, E8; pattern table).
- `kix.mergeArgs` requires `parser`. Check how the upstream program parses
  flags at the pinned version, set the matching parser (`"gnu"`,
  `"component-base"`, `"go"`, `"go-arg"`, or `"paerser"`), and cite the
  upstream file in a comment at the call. Use `"component-base"` when a
  pflag program runs through Kubernetes component-base `cli.Run` or passes
  `WordSepNormalizeFunc` to `SetNormalizeFunc`, because those programs treat
  `_` and `-` as the same character in flag names.
- `env` accepts strings, so refuse the program's credential variables as
  literal strings (pattern table) and point at a `secretKeyRef` to a Secret
  managed outside Kix or at the secret dep (S1).
- Pass `inherit scope;` to `kix.mergeGuarded`, `kix.mergeEnv`,
  `kix.mergeArgs`, `kix.checkSecretKeys`, and contract helpers that take an
  attribute set (such as `kix.contracts.secret.helpers.use`,
  `kix.contracts.smtp.helpers.settings`, and
  `kix.contracts.oidc.helpers.client`). Pass `scope` to `<contract>.check`,
  `<contract>.require`, `<contract>.requireAs`, and
  `kix.contracts.redis.helpers.requirePlaintext`, so errors report the instance and
  package automatically (Pr9).
- Check what happens when the instance is removed. If another component on
  the cluster still reads an object and deleting it would break the cluster,
  set `whenRemoved = "keep"` on it with a comment explaining what would break
  (E15, such as `cilium`'s `helmChartConfig`). Do not use `whenRemoved` for
  stored data; declare `holdsData` instead.
- Check whether the software can go back to an older version after a newer one
  has used its data. Read the upgrade notes, the downgrade page, and the code
  that reads the data format. When it cannot, set `dataVersion` on the object
  that runs it (the workload, or the custom resource an operator reads), so a
  rollback stops with `[K3398]` (E16) and the plan of an upgrade warns that
  the data may not go back. Give only the part of the version that
  decides it: `kix.image.minorVersion config.image` when patch releases share
  a data format (`valkey`), `kix.image.version` when no downgrade is
  supported (`ceph-cluster`), or the option that sets the data format
  (`kafka-cluster`'s `metadataVersion`). State the way back, if there is one,
  in the header. Check that the operator does not copy annotations from its
  custom resource to the pod template, which would restart the pods
  (`clickhouse-operator` excludes this one).

### 8. Option surface

Type only what the package reads or derives from (O6, O7). Refuse at
evaluation every combination evaluation can see, with a negative test and a
positive control (O15, T2). Defaults are public-safe; a site's value goes in
the cluster file (L1, L2). The migration guides' "match the cluster" refers
to that cluster override, never to the package default.
A refusal for a removed or renamed option starts with its change record's
id in brackets, such as `[K0001] <pkg>: ...`. Take the id from
`scripts/change-records.py next-id` (O26). People search CHANGELOG.md
for the id, and tools match it.
A package that publishes a second route declares a second `kix.options.ingress`
set under a route id (such as `options.admin.ingress`) and calls `kix.expose`
again with `route = "admin";` (package-review Na11).

### 9. Monitoring and alerts

Follow package-review "Writing a package's alerts" and `docs/src/content/docs/reference/composition-helpers.mdx` (`#monitor`).
The pattern table gives the `kix.monitor`, `kix.alerts`, and metrics-toggle
references.

## Writing the package

Before you copy a block from another package, move it to one place in the same
pull request and use it in both packages. That place is the library
(`kix/lib/vocab/`), or a file in the older package when only packages of the
same software need it (I9). If you cannot move it, write a housekeeping entry
that names both places.

### Header

The header is the package's contract for a reader who will not open the code
(Pr2). Keep it to about 100 lines. A procedure of more than a few steps goes
to a page in `docs/`, and the header names the page. Order, with the labels
new packages use (older packages also carry `DI deps:` and `Exposes:`; do not
copy those):

1. `# <directory name>: <what it runs>`, then what it installs.
2. `Dependencies:`, one per line, `(required)` or `(optional)`, what each
   brings.
3. A minimal instance that the test cluster evaluates (T5).
4. One paragraph per operational fact, with network policy last (metabase's
   header is the model).
5. `` `out`: `` the fields consumers read.
6. `Escape hatches:` the hatches and their locked paths.
7. `Limits:` ceilings with the upstream reason and where each is declared,
   what a restart loses, untested paths, host prerequisites (`tempo#Limits`,
   `falco#Limits`).

A comment that states an upstream fact names the upstream path, and copies
numbers from the source rather than memory (a reviewer found "65536
matches compose" where compose says 65535). A behaviour observed only on a
deploy says where it was observed. Operators add
   `Replicas:` and `Moving to another release:` (`cnpg-operator#Replicas`,
   `cnpg-operator#Moving`).
   A version that existing installs cannot take with a plain deploy adds
   `Upgrades:`, saying what an operator does first (`clickhouse-cluster#Upgrades`).

### Errors

Raise an error a person must fix with `scope.fail`, never a bare `throw`.
Give `message` (what is wrong), `fix` (what to change), and, when they
apply, `id` (the change record id of a removed option, such as `"K0001"`),
`option`, `dependency`, or `clusterOption`. `option` is a path in the
instance's `config` without the `config.` prefix (`"tls.secretName"`),
`dependency` is a name in its `deps` (`"database"`), and `clusterOption` is
a path in the cluster definition (`"cluster.roles.cni.binding"`). A `meta`
field is not an option, so leave `option` out. Start `fix` with a capital
letter. `scope.fail` adds the instance, so the message does not start with
a `who` prefix. Pass a list to report several problems at once
(cluster-issuer). An assertion takes the same `fix`, `id`, `option`,
`dependency`, and `clusterOption` fields. Kix shows these errors from their fields, without a
stack trace (`docs/src/content/docs/reference/package-anatomy.mdx`,
"Raising an error with `scope.fail`"). The database packages'
`_passwordCheck` is the model (cnpg-database).

Return warnings from `warnings` or `deps.<arg>.warnings` as a message string
or a record with `message` and the same optional fields. Kix prints each
warning's name before the message, and clusters configure or accept warnings
by name in `scorecard.levels` and `scorecard.exceptions`. Give each distinct
warning its own name (`rabbitmq-cluster`'s `storageTooSmall` is the model):
set `meta.name` to the package's directory name without `experimental/`,
declare `meta.warnings.<shortName> = { description = "..."; }` in
`lowerCamelCase` (with optional `level` of `"info"`, `"warning"`, or
`"error"`), and set `rule = "<shortName>"` on the warning in `warnings`,
`deps.<arg>.warnings`, or resource `_warnings`. Kix expands the name to
`package.<meta.name>.<shortName>`. Warnings that omit `rule` use
`library.packageWarning`, and warnings from library helpers such as
`scope.requireMetricsApi` keep their own `library.*` `rule`. An undeclared
short name or a `package.*` prefix in `rule` stops evaluation.

### Accepting a scorecard finding

`kix check <test-cluster> -v` prints the scorecard findings for a package's
resources, grouped by rule name. Fix the underlying issue whenever the package
can: configure probes, resource limits, `securityContext`, or explicit image
tags. If the binary exposes a health endpoint behind a flag, pass the flag and
probe it (`zfs-localpv#probe` does this for its CSI sidecars). Likewise, if
the package can add a health-check sidecar such as the CSI `livenessprobe`
sidecar, add it instead of accepting the finding.

Use `accept` only in two cases:

1. **Upstream software behavior prevents a fix**, such as a binary that serves
   no health endpoint or writes to its root filesystem. An upstream manifest
   omitting a probe does not prove the binary lacks an endpoint: verify the
   endpoint or file path in upstream's source or documentation at the pinned
   version.
2. **The package matches upstream's own manifest or Helm chart on that field**,
   and `reason` names that manifest or chart and its version (for example,
   `coredns#accept` matches kubeadm's manifest by setting a memory limit and
   no CPU limit). Check every manifest and chart upstream publishes; if one sets
   the field and another omits it, there is no precedent, so do not accept the
   finding; the warning stays.

Do not use `accept` for a package's own choice without an upstream manifest or
chart behind it (`external-dns` and `plausible` omit a CPU limit on their own
and have no `accept` entry). When neither case applies, omit `accept`, leave
the warning in place, and record what you checked in `housekeeping/`.

Pass `accept` on the builder call that creates the resource, using the rule
name from `kix check -v`:

```nix
accept = [
  {
    rule = "reliability.hasLivenessProbe";
    container = "exporter";
    reason = "exporter 0.9 serves /metrics only and has no health endpoint.";
  }
];
```

For Helm chart resources, set `accept."<Kind>/<name>"` on `scope.helm.importChart`
or `kix.helmChart` (`docs/src/content/docs/reference/helm-and-imports.mdx`,
"`accept`"). See `docs/src/content/docs/reference/resources-and-out.mdx`
("`accept`") for all fields and validation rules.

- **State the upstream fact and version in `reason`.** Cluster administrators
  see `reason` in `kix check -v`, and reviewers and future version upgrades
  verify it against upstream. `"exporter 0.9 serves /metrics only"` is
  verifiable on upgrade; `"not needed"` and `"upstream default"` are not.
  Always write the package's pinned version as a literal string in `reason`,
  even when citing another project's manifest, so `scripts/check-bump.sh` flags
  the old version on the next upgrade. Never interpolate `release`: bumping
  `release` would update the version in `reason` without anyone re-checking
  upstream.
- **Set `container` on per-container rules.** Omitting `container` accepts the
  rule across every container in the resource, including new containers added
  in later upstream versions.
- **Match option conditions.** If a package option removes the finding, guard
  the `accept` entry with `lib.optionals` on the same condition. Unmatched
  entries trigger `scorecard.unusedAcceptance`.
- **Write entries for default cluster settings.** Cluster settings such as
  `cluster.defaultLimits.cpu = "none"` can suppress findings from
  `reliability.hasCpuLimit`. Leave `accept` unconditional for those rules:
  cluster builds skip `scorecard.unusedAcceptance` when a rule sets
  `dependsOnClusterSettings = true`. Verification step 3 evaluates every
  package under default settings and fails on any unused entry, naming the
  package. That check inspects availability `none` only and omits packages in
  `skip` (`kix/package-eval.nix`), so it does not catch entries that are unused
  only at other availability levels.
- **Do not duplicate entries.** Evaluation fails on duplicate `(rule,
  container)` entries on the same resource or on empty/whitespace-only
  reasons. For a `package`-level rule, one `accept` entry on any resource in
  the package covers the whole instance.
- **Cluster exceptions override `accept`.** A `scorecard.exceptions` entry
  that sets `level` overrides `accept`. A
  cluster can also ignore package acceptances for a rule across
  the whole cluster with
  `scorecard.levels."<rule>".honorPackageAcceptances = false`.
- **Accept only `warning` and `info` scorecard rules.** Evaluation rejects
  `accept` for `error`-severity rules (fix the resource; if the image must run as
  root, document why in `needs.runAsRoot` and let the cluster accept
  `security.nonRoot` in `scorecard.exceptions`), `validation.*` and
  `podSecurity.*` checks, and `library.*` warnings.
- `accept` is omitted from rendered manifests and does not change resource
  identity hashes.
- **Accept only the rules that report a finding.** Each built-in rule checks a
  single container field, so a container with neither probe needs one entry for
  `reliability.hasLivenessProbe` and one for `reliability.hasReadinessProbe`,
  each with its `reason`. Verification step 3 fails on any entry whose rule
  reports no finding. Never accept `reliability.hasMemoryLimit`, so missing
  memory limits stay visible to cluster operators. An entry for a `package`-level
  rule covers every finding from that rule in the instance, so guard it with a
  condition that holds only when no other finding from that rule is present
  (`cilium#onlyHealthPortClashes`).

To inspect findings across packages, query `findings level name` or
`findingsOfRule rule` (`kix/package-eval.nix`), exposed as attributes of the
same names on the `every-package-evaluates` flake check.

### Documenting privileged and host-access pod settings (`needs`)

When a package's pods use privileged or host-access settings (such as `hostPath`,
`hostNetwork`, `privileged`, added Linux `capabilities`, or `runAsRoot`), pass
`needs` on the workload builder call beside `spec` to explain why each setting
is required. Packages cannot approve these settings themselves. Instead, the
cluster approves each setting beyond `cluster.podSecurity` in
`instances.<ns>.<name>.approve`. Until it does, evaluation fails with a
`podSecurity.approve` error that shows your `needs` reasons alongside the
`approve` block to add:

```nix
agent = scope.mkDaemonSet {
  name = "agent";
  needs = {
    hostPath = "agent 2.4 reads pod logs under /var/log";
    capabilities.DAC_READ_SEARCH = "agent 2.4 reads log files the kubelet writes with mode 0640";
  };
  spec = { /* ... */ };
};
```

- State the upstream behavior and literal pinned version in each reason,
  following the same standard as `accept` (never interpolate `release`).
- Settings with values (`capabilities`, `hostPath`, `hostPorts`,
  `seLinuxOptions`, `sysctls`, and `volumeTypes`) accept either one reason
  string or a non-empty attribute set mapping each value to its reason.
- Guard conditional entries with `lib.optionalAttrs` on the same option
  condition that enables the setting. Kix fails the build if `needs` names a
  setting or value the pod spec does not use.
- For Helm chart workloads, pass `needs."<Kind>/<name>"` to
  `scope.helm.importChart` or `kix.helmChart`, guarded with `lib.optionalAttrs`
  when chart values can disable the workload. If you replace a chart workload
  with `replaceResource`, remove its key from `importChart` and set `needs` on
  the replacement's builder call.
- For pods without a pod template in the build (pods an operator creates at
  runtime, or pods started with `kubectl`), assign
  `scope.createdPods { labels = { ... }; needs = { ... }; }` to a named
  attribute in `build` (both keys are optional).
  - Set `needs` for privileged or host-access settings those pods use; the
    cluster approves them in `approve.createdPods`. Because Kix cannot inspect
    pods outside the build, `capabilities`, `hostPath`, `hostPorts`,
    `seLinuxOptions`, `sysctls`, and `volumeTypes` in `needs` must map each
    value to a reason string.
  - Set `labels` when nothing in the build creates the pods and a `Service`,
    network policy, or `PodDisruptionBudget` in the namespace selects them
    (pass `self.<name>.out.labels` as the selector). When a resource in the
    build creates the pods, use `kix.run/operand-of` (or `kix.operandPolicy`)
    on the selecting resource instead of `labels`.
- For a `ClusterRoleBinding` to `cluster-admin`, or a `ClusterRole` that grants
  every verb on every resource in every API group, pass
  `needs.clusterAdmin = "<reason>"` to `scope.mkClusterResource`. Prefer
  least-privilege RBAC.
- Add the approval your package requires to its test cluster and to the
  `approvals` set in `kix/package-eval.nix` (shared entries live in
  `clusters/approvals.nix`), and document required approvals in the package
  header.
- See `docs/src/content/docs/reference/resources-and-out.mdx` ("`needs`" and
  "`scope.createdPods`") for all supported keys and validation rules.

### Jobs

Kubernetes may run a Job's pod more than once on its own: it retries a
failed pod up to `backoffLimit`, restarts the container under
`restartPolicy = "OnFailure"`, and starts a new pod after an eviction or a
node drain, possibly after the work finished. Kix also reruns every Job built
with `scope.mkJob` when its content changes or its last run failed. So every Job a package
writes must give the same result when it runs again. Check whether the work
is done and stop early, or make each step idempotent (`IF NOT EXISTS`, an
existence check before `CREATE`, an upsert, `kubectl annotate --overwrite`).
Never generate a secret or append to a log in the Job without checking first
(stackgres-database's bootstrap script is the model).

`scope.mkJob` adds `kix.run/rerun: on-change` automatically, so do not set
that annotation yourself. A Job reruns when its own manifest changes, including
any `checksum/*` annotations on its pod template. It also reruns when a
Kix-built Secret or ConfigMap read by its pod (through a volume, `env`, or
`envFrom`) changes; the Kix library includes those reads in
`kix.run/rerun-hash`, so do not add `checksum/*` annotations for them. Add a
`checksum/<name>` annotation set to `out.contentHash` on the pod template
only for resources the Job reaches over the network or the Kubernetes API
that should trigger a rerun (such as a server it bootstraps or a webhook it
checks), and omit those resources from `requires`. Kix does not know the
content of a `secret-ref` Secret, so changes to it never rerun the Job;
document this in the package header when relevant.
A change elsewhere in the graph, such as a namespace label, does not run it.

### Pattern to reference package

`pkg#name` is the text `name` in `kix/packages/stable/pkg/default.nix` or
`kix/packages/experimental/pkg/default.nix`, whichever exists.
`pkg/file.nix#name` is in another file of that folder. Search the file for the
text to find the code. Cite text that stands in the file exactly so and occurs
few times, and never a line number. `docs/scripts/check-doc-refs.mjs` checks
that each file and text exists.

| Pattern | Reference |
|---|---|
| Release binding and `startupSeconds` in one `let`, digest in `options.image` | `metabase#startupSeconds`, `metabase#digest` |
| Shared release file for a release group | `immich/release.nix`, `immich#release.nix` |
| Running version published from the image (`out.version`) | `echo-server#out.version`; among several images, `valkey#image.version` |
| Image tag checked against the vendored release (`kix.image.checkRelease`) | `cnpg-operator#checkRelease` |
| Follower image tag with `tagText` and `mkDefault` | `n8n#tagText`, `n8n#mkDefault` |
| `kix.contracts.secret.helpers.use`, read through the binding | `metabase#ek` |
| `mergeEnv` defaults and owned groups | `metabase#mergeEnv` |
| Discrete database variables through `keyRef`, owned `_FILE` twins | `metabase#MB_DB_USER_FILE` |
| URL-shaped credential through `$(VAR)` | `vaultwarden#databaseUrl` |
| `mergeArgs`, owned flags stated once with their values | `cert-manager/controller.nix#mergeArgs` |
| `mergeArgs`, refused flags from owned env groups | `keycloak#ownedFlags` |
| `mergeArgs` with `defaults` that `extraArgs` can override | `node-exporter#defaults`; a default kept first, `victoria-metrics-operator/operator.nix#defaults` |
| `mergeArgs` with `parser = "go"`, `parser = "paerser"`, and `families` | `loki/pod.nix#mergeArgs`, conditional `families` `loki/config.nix#families` and `loki/rules.nix#families`; `traefik#paerser`, `traefik#families` |
| `mergeArgs` with `parser = "component-base"` | `descheduler#component-base` |
| `mergeArgs` with a flag and its value as two words, written as a list item of `flags` | `clickhouse-logs/vector-agent.nix#mergeArgs`; several values, `spegel#--mirrored-registries` |
| `mergeArgs` on an attribute set of flags | `victoria-metrics-agent#mergeArgs` |
| `argValues` to read what `extraArgs` gives a flag | `external-dns#crdRegistry`; `reloader#valuesOf` |
| `argValues` with `boolean = true` for a boolean flag | `prometheus-operator/operator.nix#endpointSlice` |
| `mergeGuarded` on `settings` or `extraSpec` | `tempo#mergeGuarded`; `cnpg-cluster#mergeGuarded` |
| Migrations at start: Recreate, deadline from `startupSeconds`, probes | `metabase#startupSeconds` |
| Config injection into a dependency | `metabase#config.extensions`; `stackgres-database#deps.postgres.config`; `cnpg-database#helpers.requests` |
| PostgreSQL extension requests with version ranges (`requestExtensions`) | `immich#requiredExtensions` |
| Contracts: consumer `deps.<x>.contract`, provider `check` | `metabase#contract`; `stackgres-database#postgresDatabase.check`; `keycloak#deps.database.contract`; `tempo#otlpEndpoint.check` |
| `pick` as an option default with `defaultText` | `cnpg-cluster/options.nix#pick` |
| `pick` inline, header names the instance override (O19) | `keycloak#pick` |
| `atLeast` | `valkey#atLeast` |
| `accept` on a builder call, per container, with pinned version in `reason` | `cert-manager/cainjector.nix#accept`; multiple containers, `mayastor/node.nix#accept` |
| `accept` on `importChart` (`"<Kind>/<name>"`), guarded so it covers only the expected finding | `cilium#onlyHealthPortClashes` |
| `accept` matching an upstream manifest, naming both the pinned version and that manifest | `coredns#accept` |
| Ceilings: package-wide, per builder | `tempo#max`; `valkey#max`, `harbor/registry.nix#max`, `harbor/jobservice.nix#max` |
| `kix.expose`, `exposure.urlOrNull` | `metabase#kix.expose`, `metabase#urlOrNull` |
| Metrics toggle that does not restart the workload | `metabase#metricsOn`; `keycloak#metricsOn` |
| `kix.monitor` with alerts | `openbao#kix.monitor`; `clickhouse#kix.monitor` and `alerts.nix` |
| `kix.alerts` over a PodMonitor | `cnpg-cluster/alerts.nix#kix.alerts` |
| `kix.targetDownExpr` for the alert that no target answers | coredns, `CoreDNSDown`; `envoy-gateway/alerts.nix` (`job` labels) |
| `kix.reconcileErrorsAlert` for an operator | `cnpg-operator#reconcileErrorsAlert`; `victoria-metrics-operator#reconcileErrorsAlert` (`job` labels) |
| `kix.healthCheck` with a script file | `victoria-metrics-agent#health-check.py` |
| `kix.webhookCheck` | the last build entry but one of cnpg-operator |
| Checksum annotations from `out.contentHash`, `enableServiceLinks = false` | `metabase#checksums`, `metabase#enableServiceLinks` |
| Facade: consumer-namespace Secret, server-namespace Job | `clickhouse-database#bootstrapJob`; stackgres-database |
| Facade resources in the server's namespace named with the consumer's namespace | `clickhouse-database#serverSideName` |
| Job whose inputs can change: fixed name with no content hash, `scope.mkJob` (sets `kix.run/rerun` automatically), and `checksum/*` only for resources reached over the network or the Kubernetes API | `stackgres-database#bootstrapJob`; `clickhouse-database#bootstrapJob` |
| Privileges injected into a facade, with the upstream file for each, and asserted on `out` | `plausible#requiredGrants` |
| Migrations in an init container sharing the server's env and mounts (`kix.withMountsOn [ "migrate" "plausible" ]`) | `plausible#initContainers`, `plausible#withMountsOn`; optional init container sharing only a mount, `vaultwarden#dataMount` |
| One volume written by an init container and read by the main containers (two mount records, one `readOnly`) | `n8n#tokenMount` |
| Literal credentials refused in `env` | `plausible#literalCredentials` |
| Config-derived egress (a port read from config) through `kix.operandPolicy`, setting `operandOf` to the resource that creates the pods (or `null` when a pod template in the build matches `selector`) | `cnpg-cluster#storeOutside`, `cnpg-cluster#backupEgress` |
| A step after the migrations on one replica of a dependency: an init container running a sibling script from a ConfigMap, with a checksum annotation | `plausible#replicateContainer`; `plausible/replicate.py` |
| One alias, two implementations, a contract file | `kix/contracts/experimental/clickhouse.nix`; `clickhouse#contract.check`, `clickhouse-cluster#contract.check` |
| Credentials dependency accepting either a Secret or a cloud identity (`kix.cloudIdentity.use` and `credentials.bind`) | `external-dns#cloudIdentity.use`, `external-dns#credentials.bind`; `providers.nix` (`cloud`) |
| Cloud identity when one package owns the ServiceAccount and another chooses the cloud (`kix.cloudIdentity.useIdentity`, `ambientProblem`, `out.identityCloud`, `out.ambientCloud`) | `cert-manager/common.nix#controllerCredentials`, `cert-manager/controller.nix#credentials`, `cert-manager#identityCloud` (`useIdentity`, `out.identityCloud`); `cluster-issuer#ambientSolversOf` (`ambientProblem` per solver without credential fields), `cluster-issuer#identityGoesTo` (`use` with `cloud = null` and `identityGoesTo`); `kix/lib/tests/units/cloud-identity.nix` (`holderPackage`, `callerPackage`, `storagePackage`, `databasePackage`); publishing `out.ambientCloud` from an upstream spec field: `stackgres-object-storage#ambientCloudOf`; `useIdentity` and `annotationsFor` for an operator-created ServiceAccount, locked in `extraSpec`: `stackgres-cluster#identityLocks` |
| IAM policies a cloud role needs: vendored from upstream in `iam/` (crd-vendoring skill), filled in with the instance's names, and published as `out.iamPolicies` (users read them with `kix out <cluster> <instance> iamPolicies`) | `karpenter/iam.nix`, `aws-load-balancer-controller/iam.nix` |
| Ingress controller whose load balancer runs outside the cluster (`out.externalRouter`, read by `kix.expose`), and a load balancer provider that serves one class (`meta.loadBalancerClass`) | `aws-load-balancer-controller` |
| Cloud identity on a ServiceAccount created by an operator (`kix.cloudIdentity.annotationsFor`, written to the custom resource and locked against `extraSpec`) | `cnpg-cluster#identityLocks` |

Always declare a cloud identity dependency on the package that owns the
ServiceAccount, because a ServiceAccount carries a single identity:

- `kix.cloudIdentity.use { inherit scope dep cloud; arg; identityGoesTo ? null; supportedClouds ? null; }`:
  unpacks a dependency that accepts a Secret or (when `cloud` is `"aws"`,
  `"gcp"`, or `"azure"`) a cloud identity, such as `external-dns`. When
  `cloud` is `null` because another package owns the ServiceAccount, pass
  `identityGoesTo` naming that instance's identity dependency so the error's
  fix points there. If the package supports only specific clouds regardless
  of `config`, pass `supportedClouds` (such as `[ "aws" ]` in `tempo` and
  `cnpg-cluster`) so Kix reports that other clouds are not supported yet and
  omits the suggestion to change `config`.
- `kix.cloudIdentity.useIdentity { inherit scope dep secretGoesTo; arg; cloud ? ...; }`:
  unpacks an optional cloud identity on a package that owns the ServiceAccount
  while another package chooses the cloud and accepts any Secret (`secretGoesTo`
  names where to pass a Secret instead). Omit `cloud` and publish
  `out.identityCloud = credentials.cloud` when dependents choose the cloud; or
  pass `cloud = <dep>.out.ambientCloud` when a dependency chooses the cloud.
- Set `arg` to the dependency argument name in `build` (for example,
  `arg = "providerCredentials";`) in both helpers. Evaluation errors then name
  `deps.<arg>` and set the error's `dependency` field, so cluster authors know
  which dependency to fix even when a package has more than one.
- Rendering the identity: pipe a Kix-built ServiceAccount through
  `credentials.bind`. When an operator creates the ServiceAccount from a custom
  resource instead, take `cloudIdentity ? null` in `build` and pass
  `credentials.identity` (from `use` or `useIdentity`) to
  `kix.cloudIdentity.annotationsFor { inherit scope; identity = credentials.identity; provider = cloudIdentity; }`
  (returns empty `serviceAccountAnnotations`, empty `podLabels`, and `requires = [ ]`
  when `identity` is `null`). Add the returned `requires` list to the custom
  resource's `requires` so Kix deploys any in-cluster cloud identity webhook
  first.

A package that chooses the cloud while another package owns the ServiceAccount
never accepts a cloud identity. It keeps any static Secret and any upstream
setting for using ambient pod credentials. If the ServiceAccount package
depends on it, publish `out.ambientCloud` (`"aws"`, `"gcp"`, `"azure"`, or
`null` when using a Secret). If it depends on the ServiceAccount package, check
`kix.cloudIdentity.ambientProblem { cloud; holder; }` in `assertions`.
When the ServiceAccount package itself exposes an `out` builder that chooses
the cloud (such as `out.mkSecretStore` in `external-secrets`), there is no
`holder` dependency to pass. Instead, call
`kix.cloudIdentity.ambientProblem { cloud; holderName = "${scope.namespaceName}/${scope.instanceName}"; identityCloud = credentials.cloud; }`
in the builder, and pass any non-null result to the consumer's `scope.fail` so
the error names the consumer instance.

A script of more than a few lines is a sibling file read with
`builtins.readFile`, so it can be linted and run alone
(`clickhouse/health-check.py`, shared with clickhouse-cluster).

Kix evaluates Nix expressions in its local store and writes files with `builtins.toFile`
(and renders Helm charts through `scope.helm.*`), but it cannot run Nix
derivation builds (`pkgs.runCommand`, `pkgs.stdenv.mkDerivation`,
`pkgs.writeText`). Never use a derivation builder inside a package or cluster
definition.

## The files a complete change touches

Mandatory:

1. `kix/packages/experimental/<pkg>/default.nix`.
2. `kix/package-eval.nix`: a `settings` entry when the package needs deps or
   config to evaluate at `none` and `zone` (keycloak has one),
   and a `refusesWithoutDefaultLimits` entry when the package or one of its
   dependencies requires a default limit to build.
3. `clusters/test-<pkg>.nix`: every toggle on, each optional dependency
   present at least once, a `cilium` instance and `networkPolicy.enable = true`
   so the kind deploy runs under default deny, and a header with the build
   command and `Kind:   scripts/kind-for-test.sh <pkg>`
   (`clusters/test-keycloak.nix:1-13`). Beside it, add
   `clusters/test-<pkg>.kind.json` (`clusters/test-clickhouse.kind.json`). Put
   the kind config there (with `"disableDefaultCNI": true` so Cilium enforces
   policy), along with any node image, commands that create Secrets Kix does
   not manage, environment variables such as `SOPS_AGE_KEY_FILE`, and deploy
   flags such as `--timeout`. The header of `scripts/kind-for-test.sh` lists
   every field. Explain `.kind.json` choices, such as why the cluster needs
   three workers, in the `.nix` header. A dependency from an unmerged change
   is a `kix.mkImport` stand-in; note the merge order. If the package's
   network intents target `host`, `remote-node`, `cluster`, or the API server,
   also test it with standard `NetworkPolicy`: add it to
   `clusters/test-netpol-gke.nix` or `clusters/test-netpol-eks.nix`, run
   `kix check`, and inspect the generated policies and any
   `security.noWidenedNetworkPolicy` findings.
4. Nothing in `flake.nix`: `clusters/test-<pkg>.nix` registers itself under
   the key `<pkg>`. A cluster kept in a directory, such as
   `clusters/test-<pkg>/kind.nix`, needs a line under `clusters` there.
5. `kix/lib/tests/units/<pkg>.nix`: names `<topic>-<what>`, helpers as in
   `kix/lib/tests/units/keycloak.nix:9-23`. Take what `unitHelpers` in
   `kix/lib/tests/default.nix` offers, such as `failedMessages`,
   `evalCaught`, and `cilium`, instead of writing it again. Each `evalFails` has a positive
   control (T2). Two instances in two namespaces (Na2, Na10) and each
   optional dependency absent (D15) are evaluated here with `mkCluster`, so
   they are committed, not a scratch run.
6. `housekeeping/YYYY-MM-DD-slug.md` for each problem noticed and not fixed
   (`grep -ril <keyword> housekeeping/` first).
7. `ROADMAP.md`: the package under "Service catalog (prebuilt packages)" with
   release and evaluated or deployed status; gaps found in Kix become items.

Conditional:

8. `clusters/test-<pkg>.rules-test.yaml` when the package ships alerts
   (auto-discovered, `kix/lib/mkFlake.nix`).
9. `kix/contracts/stable/<name>.nix` (or `experimental/<name>.nix`) and
   `kix/lib/tests/units/<contract>.nix` for a new contract. A new field on
   any contract: `git grep -n` an existing field
   name to find every list of fields (`docs/src/content/docs/reference/`, the kix-migration
   skill) and add it there.
10. Provider packages the consumer exposed gaps in, with their tests (step 4).
11. `crds/` with `crds/sources.txt`, and `rbac/` (crd-vendoring skill); sibling
    files such as `health-check.py`, `release.nix`, and `alerts.nix`.
12. `clusters/test-<contract>-swap/` for a second implementation of an alias,
    and `flake.nix` to add both clusters to `clusters` and a `<contract>-swap`
    check to `checks`. The check builds its clusters with Nix alone, so they
    render no Helm chart. When the move between the implementations needs
    a kind run under Cilium, give it builds of its own with Cilium
    (`clusters/test-loki-swap/kind-*.nix`).
13. `docs/src/content/docs/reference/` and `docs/src/content/docs/concepts/`,
    and the kix-migration, package-review, and crd-vendoring skills and this
    one, when a lib API, role, `meta` key, or convention changes (T6).
14. `kix/lib/eval/roles.nix` and `kix/lib/flavors/*.nix` only for a new role.
15. `.github/bump/sources.toml` when the package sets `meta.version`: add a
    table with `packages` and `repo` for the upstream repository, or add the
    package to an existing upstream table. `.github/workflows/bump-detect.yml`
    reads this file every day to start version upgrades and fails if a
    package with `meta.version` is missing.

## Verification ladder

Cheap first. Each step assumes the earlier ones pass.

```bash
F=--extra-experimental-features; P=pipe-operators
git add -A kix/packages/experimental/<pkg> clusters kix/lib/tests                     # 0. the fetcher sees nothing untracked
nix run .#kix -- check <cluster>                                         # 1. check the test cluster (every toggle on) and read its warnings. Kix renders Helm charts, including Cilium in the test cluster, while nix build .#cluster-<cluster> cannot.
nix build .#checks.x86_64-linux.kix-lib-tests $F $P                      # 2. unit tests, negative tests with controls
nix develop -c bash -c 'cd cli && cargo test -p kix-cli --test commands_test -- --ignored flake_checks_evaluate_with_helm'  # 3. every-package-evaluates (defaults at none and zone, default limits off, option contract, settings entry, no unused `accept` entry at availability none) and each cluster's PackageInstance wiring, with Helm charts rendered. Builds Kix and evaluates every cluster (about 10 minutes on 8 cores)
nix build .#checks.x86_64-linux.rules-cluster-<cluster> $F $P            # 4. promtool check and the .rules-test.yaml (alerts only; use ./scripts/cluster-checks.sh if the cluster uses Helm)
nix build .#checks.x86_64-linux.{clickhouse,postgres,gateway,loki}-swap $F $P # 5. the contract's swap check (contract changes only)
nix shell nixpkgs#uv -c uv run --frozen scripts/vendor-crds.py --check   # 6. CRDs only
nix run .#kix -- check homelab-kind                                       # 7. smoke over the full package set
scripts/check-clusters.sh -j 4 /tmp/checks-<pkg> <cluster>...            # 8. run kix check on every cluster that uses the package (omit <cluster>... to check all clusters). Writes one log per cluster.
```

`<cluster>` is the key under `clusters` in `flake.nix`. When `every-package-evaluates`
fails, `evaluate level name` (`kix/package-eval.nix`) evaluates one
package at one availability level, and `evaluateWithoutDefaultLimits name`
evaluates it with both `cluster.defaultLimits` fields set to `"none"`. From
the worktree root, with `$PWD` absolute:

```bash
nix eval --impure --raw $F $P --expr "let f = builtins.getFlake \"$PWD\"; lib = f.inputs.nixpkgs.lib;
  pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux;
  r = import $PWD/kix/package-eval.nix { inherit lib; kix = import $PWD/kix/lib { inherit pkgs lib; }; };
  in builtins.deepSeq (r.evaluate \"zone\" \"<pkg>\") \"ok\""
```

One lib test: `nix eval --impure $F $P --expr '(import ./kix/lib/tests { }).tests.<name>'`.

Start the kind cluster (handover step 3) as soon as the test cluster
builds, in the background: for a package whose risk is at runtime
(migrations against a provider's version, privileges, runtime limits) the
deploy is the slowest and most informative step.

## Handover

1. **Self-check.** Run the `package-review` skill as written ("How to run a
   review"). Fix every blocker and should-fix.
2. **Red team.** A fresh agent, given the code and not your conclusions, runs
   package-review and `docs/src/content/docs/concepts/packages-and-clusters.mdx` against the change. Past passes found
   Keeper ACLs, a silently dropped config injection, and a dangerous upstream
   default (`discussions/148_clickhouse_packages_plan.md:150-157, 179-188`).
   Take every finding, or record in housekeeping why not.
3. **Kind deploy.** Run `scripts/kind-for-test.sh <key>`, then run the deploy
   command it prints. The script creates the kind cluster from `.kind.json`
   (where `"disableDefaultCNI": true` lets Cilium from the test cluster
   enforce policy), runs any `setup` commands, and prints the deploy command
   with the right key, context, flags, and environment variables. Pass
   `--dry-run` to print the kind config and commands without running them. If
   the cluster has its own `scripts/kind-*.sh`, `kind-for-test.sh` exits 3 and
   names that script; run it instead. For a package with a `zone` mapping,
   also deploy on three workers with
   `"labels": { "topology.kubernetes.io/zone": "a" }` (and `"b"`, `"c"`) in
   the kind config, as in `clusters/test-reloader/kind.kind.json`. When a
   deploy shows that `.kind.json` is wrong or incomplete (for example, too
   little CPU), fix it in the same change. Run clusters one at a time.
   Kind finds what evaluation cannot: a wrong uid, a duplicate extension, a
   cross-namespace `untrackedRef`, a config-kind readiness condition, a
   missing grant, a runtime OOM-killed by its own `nofile` sizing. Fix real
   bugs in the package.

   If what you are testing depends on k3s (such as ServiceLB or another
   component k3s bundles), deploy on k3s too. Add
   `clusters/test-<key>.k3s.json`, run `scripts/k3s-for-test.sh <key>`, and
   run the deploy command it prints. Like `kind-for-test.sh`, the script
   creates a k3s cluster in Docker with k3d, and its header lists the JSON
   fields (such as `k3sArgs` for k3s server flags). See
   `clusters/test-k3s-cilium.nix` for the Cilium values that k3s in Docker
   needs, and `scripts/k3s-cilium.sh` for a complete test script.

   While the deploy waits out a CrashLoopBackOff, read the failing
   container's logs (`kubectl logs <pod> -c <init container> --previous`)
   instead of waiting for the verdict. A change only to a dependency (a
   facade's grants) leaves the consumer's pod template unchanged, so delete
   the crash-looping pod once the dependency's Job completes. A first deploy
   halted part way (a transient image pull error) can leave a webhook
   configuration without its Service. The next deploy writes the Service
   again, so its plan lists the custom resources the webhook guards as not
   checked. If the Service was deleted and the build did not change, the plan
   refuses them instead; `kix deploy <cluster> --reconcile` writes the Service
   again.
   End with one request through the real path (an event in, a row out), not
   only green probes. At a genuine environment wall (a kernel module,
   read-only sysfs, hugepages) use an upstream knob, confine the part in the
   cluster file, and state the limit in the header and the pull request.
   Packages are not bent to fit kind.

   The program runs as the package's own ServiceAccount, never with an
   admin kubeconfig. Check each rule from the client-call research:
   `kubectl --context <context> auth can-i <verb> <resource> -n <ns> --as
   system:serviceaccount:<ns>:<sa>`. A list or watch at startup is the
   usual miss.

   A fresh install misses what breaks clusters already running the
   package. So, on a new kind cluster, deploy the package as it is on main,
   then deploy the change on top:

   ```bash
   git fetch origin && git worktree add ../kix-wt/main origin/main
   nix run .#kix -- deploy <cluster> --flake ../kix-wt/main --context <context> -y
   nix run .#kix -- deploy <cluster> --context <context> -y
   ```

   The second deploy applies with no extra flag (`--accept-migrations`,
   `--force-conflicts`, or any other the fresh install did not need) and
   reaches ready. An object its plan deletes or keeps as an orphan is one
   existing installs lose. This catches a new required input that existing
   installs lack (a Secret the new version reads), a data migration in a
   stateful package (an object renamed, or replaced by one of another kind
   when both hold data by their `kix.run/holds-data` annotation), renamed or
   removed objects, and an immutable-field change that deletes data when Kix
   replaces the object (such as changing `spec.storageClassName` on a
   PersistentVolumeClaim). Also check the upgrade plan's `↻` lines:
   replacements that keep data succeed without flags, even when deleting and
   recreating the object causes downtime (such as changing `spec.selector` on
   a Deployment) or leaves existing StatefulSet volume claims unchanged. A
   deliberate breaking change that cannot pass says in the header's
   `Upgrades:` paragraph what an operator does. A new package has nothing
   on main; skip this deploy.
4. **Docs and skills.** Update what the change touched (file list, items 13
   and 14). The pull request lists the upstream facts with their paths, the
   checks run and their results, what could not be verified, and the
   housekeeping entries filed. When a package-review item proved wrong, add a
   "Checklist feedback" line and fix that skill in the same change.
5. Nothing merges without the user.

## Upgrading the version a package pins

A version bump is rarely one line. Upstream moves ports, probes, flags,
RBAC rules, and the image's user between releases, and files outside the
package cite the version. The work is done when `scripts/check-bump.sh`
prints `check-bump: PASS` and the upgrade deploy below has run.

### Order of work

1. Decide the target and read what changed upstream.
2. Deploy the old version on kind and write state, before you edit any file
   of the package. Editing first forces you to undo the edits to get the old
   version back.
3. Edit and commit.
4. Deploy the new version over the old one, verify, and test going back.
5. Run `scripts/check-bump.sh <package-dir> <old-version>` until it passes.

`scripts/upgrade-package.py` does the fixed parts. `read` prints a summary of
what changed upstream and collects the full texts in a folder. `risk` says
whether the update needs the whole upgrade test: the package vendors
definitions, runs an operator, or stores data, or the version crosses a major
or more than one minor release. `test` runs that test. Its header has the options. `cannot-test` says why
the script cannot test a package: a `kind-limit`, or no cluster with a
`.kind.json` except those with their own `script`. The bump workflow then asks
for no result and lets the judge test the update, so give a new package an
ordinary kind cluster when it can run on one.

### The target and the upstream changes

- The target is the latest stable upstream release, unless the task names
  another. When you stay on an older line, name the newer release and say
  why you did not upgrade to it. Confirm the target's images exist for every
  platform the old ones did: a release whose image publishing failed is
  followed by a fix release.
- `.github/workflows/bump-detect.yml` reads `.github/bump/sources.toml` every
  day to find new upstream releases. It picks the newest release whose images
  are published in their registries, checking every image option whose default
  `tag` contains the package's pinned version. Keep the release version in the
  default `tag` of every image that upgrades with the package so the workflow
  checks it. To skip a specific release, add
  `"<version>" = "<reason>"` to `skip` in the package's entry. To keep a
  package within its pinned major or minor version, set `track = "major"` or
  `track = "minor"` with a comment explaining why. If upstream supports
  upgrading only one minor version at a time, set `through = "minor"` with a
  comment citing upstream's rule. If upstream releases almost every day, set
  `every-days = 7` with a comment giving the reason.
  If the package's test cannot run in full on kind, say why in `kind-limit`.
- Upstream can also build an image again under the tag a package pins. The
  same daily check finds such a build (`.github/bump/rebuilt.py`), and
  `.github/workflows/bump-rebuilt.yml` moves the digest once the package's
  upgrade test passes. No agent reads that update. A package that stores data
  gets it only when a data script reads its data back (see "The upgrade
  deploy").
- Read the notes of every release between the pinned version and the
  target. Release notes omit what a package depends on. Also compare
  upstream's own deployment files between the two versions (manifests, Helm
  chart templates, the Dockerfile, the default config) for ports, probes,
  flags, environment variables, RBAC rules, the image's user, and files the
  image now ships. A package that copies any of these follows them.
- Write down what upstream says about which versions can upgrade directly
  to which, and about going back. Upstream often says nothing. Then say
  what you learned from its source or from testing.
- Find the Kubernetes versions the upstream project supports for the target
  release, and note where it states them. Prefer an explicit support policy,
  compatibility matrix, or requirements page. Fall back to the versions
  upstream tests in CI or end-to-end runs only when it states no support
  range, and use `go.mod`'s `client-go` version only as a last resort. This
  range goes in `meta.k8s.supported`, which warns when `k8sVersion` falls
  outside it.
- Check whether anything fails outside that range. Count only concrete
  incompatibilities: an API version the package emits or the workload reads
  that older Kubernetes releases do not serve, a CRD validation rule added in
  a specific Kubernetes version, a startup version check in the upstream code,
  or a confirmed upstream failure report. Do not treat a support table alone
  as proof that other versions fail. Confirmed failure bounds go at the top
  level of `meta.k8s`, which fails the build.

### The edit

- Record upstream's supported or tested versions in `meta.k8s.supported`
  using `minVersion`, `maxVersion`, and a `source` naming the document or
  workflow. For an open-ended range ("1.25 and later"), set only `minVersion`
  (or only `maxVersion`). When upstream neither states nor tests a Kubernetes
  version range, omit `supported` and note that in the pull request.
- Set top-level `meta.k8s.minVersion` or `meta.k8s.maxVersion` only when you
  have concrete evidence that versions outside that bound fail, and explain
  what fails and how to fix it in `reason`. If a new bound rejects a version
  the package previously accepted, add an `error` change record and start
  `reason` with its ID in brackets (`[Kxxxx]`).
- Before setting a hard bound, check whether the package can disable just the
  incompatible feature on older clusters. Read `clusterConfig.k8sVersion` in
  `build` and compare it with `kix.versionAtLeast` or `kix.versionAtMost`
  (leaving upstream's defaults enabled when `k8sVersion` is `null`). For
  example, `kube-state-metrics` disables collectors whose APIs the cluster
  does not serve and omits their resource types from its ClusterRole, so it
  keeps `minVersion = "1.25"` instead of requiring Kubernetes 1.36.
- Add or update the package's entry in `ranges` in
  `kix/lib/tests/units/k8s-window.nix`, listing versions for `accepts`,
  `warns`, and (when top-level `meta.k8s` sets a bound) `refuses` and any
  `[Kxxxx]` `id`.
- Every stable package must accept all Kubernetes versions in the release
  window (`kix/lib/core/kubernetes.nix`), enforced by the
  `k8s-window-stable-packages-cover-it` test. If an upstream upgrade drops a
  version in that window, keep the package working across the window or hold
  the upgrade. Moving the release window is a release decision, so ask first.

- List every image the package renders, including images an operator is
  told to deploy, and decide for each whether it moves.
- Pin the multi-arch index digest of each new tag. Check your lookup first:
  it must return the digest the package already pins for the old tag. When
  it does not, upstream may have built the old tag again. Then
  `crane manifest <repository>@<pinned digest>` still shows the pinned image.
- Re-vendor CRDs and roles with `scripts/vendor-crds.py` (crd-vendoring
  skill).
- Re-check every `accept` entry in the package (`grep -rn -A4 'accept' <pkg>`)
  against upstream at the target version. If the reason still holds, update the
  version string in `reason` to the target version. If upstream fixed the gap
  (for example, by adding a health endpoint or setting the missing field),
  remove the entry and configure the probe or field. `scripts/check-bump.sh`
  flags any `reason` that still names the old version, and verification step 3
  fails on any entry that no longer matches a finding. Run
  `kix check <test-cluster>` and compare its warnings against the old version:
  for each new warning, fix the cause or accept it (see "Accepting a scorecard
  finding"), and list it in the pull request.
- Add or update the header's `Upgrades:` paragraph. It says whether the new
  version works with what the old one left behind, whether going back
  works, and what an operator does to go back.
- Add a change record. Its text tells the user what changes for them and
  what to do. Choose the kind from what a user who upgrades gets, and name
  the other kind you considered in the pull request. If the old version
  cannot read data the new version writes, list the steps in order: what to
  check before upgrading, what to back up, what cannot be undone, and how
  to go back. Include only steps you ran yourself or steps upstream
  documents for the version users are upgrading from. Refer to resources
  (such as Deployments or pods) so the steps work for any instance name.
  Cover every upstream breaking change that requires users to act or
  changes where their data goes. For updates not reported as routine, the
  bump workflow runs a second agent to check and correct records against
  upstream (`.github/bump/review.md`). A judge then tests the update again
  when it is risky, crosses a major version, or changes a package that stores
  data (`.github/bump/judge.md`, and `stores_data` in
  `scripts/upgrade-package.py`). An update that the judge sends back is repaired
  and judged again, up to three tries in all.

### Files outside the package

`scripts/check-bump.sh` finds these and lists every place the old version
still appears. Update each place, or say why it stays.

- `docs/src/command-output/`: leave these files alone. Each Kix release
  regenerates the captured command output in the docs, so
  `scripts/check-bump.sh` skips them.
- `kix/lib/tests/units/`: a test that names the next version as one the
  package must refuse fails after the bump. Move it up.
- `ROADMAP.md`, where the package's entry cites its release.

### The upgrade deploy

Use the package's test cluster (file list, item 3). When the update needs the
whole test, run `scripts/upgrade-package.py test <key> <old commit>`. It does
steps 1 to 3, and goes back to the old version and forward again. It writes
and reads data with `clusters/test-<key>.data.sh`. When a package stores
something and has no such file, write one with its next upgrade. Name each
package whose data the file reads back in a line of its header, such as
`# covers: stable.valkey`. Pass the
`result.json` it writes to `check-bump.sh` as the fourth argument. Steps 4 to 6
stay with you. For another update, use the kind deploy in "Handover", step 3,
with these additions.

1. Deploy the old version. Confirm it works by using it, and do not rely on
   pod status alone.
2. Write state that exercises what the package stores or manages: data in a
   volume, objects it reconciles, records it keeps. A package with
   dependents in the repository has one in the test cluster. If the upgrade
   crosses a major version or migrates data, create each kind of data or
   resource the new version migrates and use the features upstream changed.
3. Deploy the new version with the same command and no extra flag. The plan
   names the old and the new version.
4. Check what the software itself reports. A deploy can return before an
   operator has finished upgrading, and it can report success when an
   operator has refused the change. Read each pod's image digest, the
   version the program logs or serves, an operator's status fields, and the
   PackageInstance version.
5. Check that the state from step 2 is intact and that the package does new
   work. A ready pod does not show this: Grafana 13.3 ran ready with every
   data source missing.
6. Test going back in the way that fits the package. For software that
   keeps data files, start the old version on a copy of the files the new
   version wrote. For an operator, deploy the old package over the new one
   and read what the operator reports. Report the exact result. Look for an
   upstream setting that permits going back, and test it.

### Working beside other agents

- `kind create cluster` and `kind delete cluster` change the current
  context in the shared `~/.kube/config`. Pass `--kubeconfig
  /tmp/kc-<cluster>` when you create the cluster, and set `KUBECONFIG` to
  that file for every command.
- Reach a Service with `kubectl exec`, or pick an unused local port for a
  port-forward and start it again after each deploy. A forward stays on the
  old pod.
- Leave no login in the shared `~/.docker/config.json`.
- Run one large Nix job at a time. When two jobs need the same store path, one
  waits on a lock and prints nothing. If you run the `every-package-evaluates`
  test during a kind deploy, one of them can wait for an hour.
- Delete your kind cluster when you finish. Each worktree that runs a cargo
  test builds its own target directory under
  `$XDG_CACHE_HOME/kix-cargo-target`. Delete it when the worktree goes.
