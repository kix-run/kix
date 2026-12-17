# 195: Library health review and clean-up

**Status:** Implemented (#594 to #622, 2026-12-15 to 2026-12-16). Adam asked for the whole programme on 2026-12-15 and let the work merge without a review from him.
**Related:** `kix/lib/architecture.md`, `.claude/rules/versioning.md`

## 1. What the review found

Five reviewers read all of `kix/lib` on 2026-12-15 (commit 1c2755bd6), one
area each, against the same checklist. Each scored its area 3 on a scale
where 1 is clean and 5 is badly tangled.

| | 1 Sep 2026 | 15 Dec 2026 |
|---|---|---|
| Library code, lines of Nix outside `tests/` | 13,000 | 37,000 |
| Library tests, lines | 1,600 | 74,000 |
| `architecture.md` | 17 KB | 66 KB |

The design itself holds: sealing with `builtins.toFile`, string context as
the dependency graph, facts as a second context channel, the resolver
ladder, the hook contract, the one error record, `mkContract`, and the data
table in `core/kind-facts.nix`. Comments are in good shape. None cites a pull
request or an issue.

The drift has one main cause. When a feature needed a decision the library
already made, it often made the decision again where it was working, instead
of extending the code that owned it. The copies then drifted apart. The
same pattern shows in the documentation: `architecture.md` gained a sentence
per feature, and some rows of its file table are now 400 words long.

### 1.1 Patterns

- **One decision, several owners.** A custom kind's declaration is checked
  in three or four places. Each dependency is resolved three times. Three
  walkers read the objects a pod spec refers to. Two lists say which API
  groups are built in, and they disagree. "Runs as root" has three
  definitions. Two pieces of code decide who provides DNS. Three helpers
  merge a user's overrides with keys a package owns, each with its own
  options.
- **God functions.** `buildCluster` is one `let` of about 1,760 lines with
  nine policy checks written into it and forced by an 11-deep `seq`.
  `importChart` is about 850 lines. Four workload builders were copied from
  one another and their checks have drifted apart.
- **Plugin edges.** Network policy is also decided in four places under
  `eval/`. Availability is a plugin in name only. `core/error.nix`, in ring
  0, imports the rule registry, which imports a file of the netpol plugin.
- **Attributes beside the manifest.** A sealed resource carries about 26
  attributes, and a leading `_` does not mean private.
- **Ways to report a problem.** About 25 mechanisms, including eight ways to
  stop the build and nine ways to set or waive a finding's level.
- **Leftovers.** Refusals from 0.10 with no `remove-in`, exports with no
  callers, and a legacy form of `operandPolicy` that no caller uses.

### 1.2 Bugs the review found

1. A Helm chart that renders a CronJob fails to build (`helm.nix:690` routes
   by `selectorKinds`, and the raw-workload refusal uses `builtKinds`).
2. A `scorecard.exceptions` entry that names an object, instance, owner, or
   container never matches a namespace or cluster finding.
3. `eval/validate-crds.nix` and `core/api-groups.json` disagree on which API
   groups are built in.
4. The option-contract error points to a docs page that does not exist.
5. Phase 1 evaluates every instance's options at availability `none`, and
   function-shaped config injections read that config.
6. With the scorecard off, the cluster's level settings and a package's
   declared warning levels do not apply, though they are still checked.
7. `reliability.volumeHasSource` and three other checks for objects that
   Kubernetes rejects, or that do nothing, only warn by default.
8. Builder errors inside `scope.forNamespace` name an instance that does not
   exist, several validators put the instance only in the message text, and
   six `kix.expose` errors name no instance.

## 2. Plan

Work goes in waves. A refactor in waves 2 and 3 keeps every manifest the
same: the `homelab-kind` manifest directory must keep its store path, and
the Change kind check must report no changed cluster. A change that alters
output ships on its own with a change record. Structural pull requests get
one red-team review for strategic fit.

Status: `[ ]` open, `[x]` merged (with the pull request), `[-]` dropped
(with the reason, and a housekeeping entry if the problem stays).

### Wave 1: bugs

- [x] W1.1 Helm CronJob route: route by `builtKinds`, take the template path
  from `core/workload-kinds.nix`, add a test. (#596)
- [x] W1.2 Scorecard targets: one rule evaluator for all four subjects, so
  namespace and cluster findings resolve with their full target. Flatten
  the rules once per cluster. (#600)
- [x] W1.3 Option-contract error: correct the docs link, one copy of the text. (#595)
- [x] W1.4 One table of built-in API groups, read by `validate-crds.nix`,
  `core/facts.nix`, and the CLI's `is_known_api`. (#598)
- [x] W1.5 Errors name the right instance: builders and validators fail
  through the scope's `fail`; `kix.expose` and the other vocab helpers that
  have `scope` use `scope.fail`. (#599)
- [x] W1.6 Level settings apply with the scorecard off. One
  `scorecardEnabled` in the cluster context. (#597)

### Wave 2: clean-up that changes no manifest

- [x] W2.1 Remove leftovers: the `who` and `what` refusals (K6417, K0998),
  K4732, `kix.kixCRDs` (K5132), the `spec` form of `operandPolicy`, dead
  exports (`resourceId`, `packageLabels`, `_injectMounts`, internals under
  `kix.*`), and dead keys in `helpers.instancePartResources`. Make
  `change-records.py due` list an `error` record without `remove-in` once a
  minor release has passed. (#603, #617, #619)
- [x] W2.2 Shared helpers in `eval/`: instance keys, store-path keys,
  `dedupeByPath`, one closure walk, `packageLib.isImport`, `util.groupOf`
  everywhere, one list of network-policy kinds, one owner for the build
  arguments the library supplies, `peekedMetas` passed down. (#602)
- [x] W2.3 Split `vocab/compose.nix` by topic, with explicit exports and
  `vocab/default.nix` as the only aggregator. Break the vocab and contracts
  import cycle. Build the three `kix` sets (packages, cluster functions,
  cluster modules) from one list, and remove the package-level `kix.mkEnv`. (#605)
- [x] W2.4 Comment and description rot (list in the reviewers' reports). (#604)
- [x] W2.5 Flavors: a `platform-storage` helper, shared GKE code, kind's
  CoreDNS intents through `intents.coredns`. (#601)

### Wave 3: structure

- [x] W3.1 Split `buildCluster`: one file per cluster check returning
  assertions, one `checks` list in place of the `seq` tower. (#608)
- [x] W3.2 Hand phase-1 results forward: resolve availability and the
  package's `kix` before phase 1, evaluate the config once, keep the
  `resolveArg` records, one owner for the DNS provider and its root, one
  deploy-root field on instance views. (#615)
- [x] W3.3 One kind declaration (`declareKind`) that validates once, used by
  `scope.mkCRD`, `mkCRDRef`, and charts, out of `core/resource.nix`. (#606)
- [x] W3.4 One pod-workload builder for Deployment, StatefulSet, DaemonSet,
  Job, CronJob, and chart workloads, and one sealer for namespaced and
  cluster-scoped objects. `core/pod-spec.nix` becomes the one reader of pod
  references. (#614)
- [x] W3.5 Network policy inside the plugin: one enforcer lookup, consumer
  ingress through the enforcer, instance `platformIntents` moved to the
  plugin. Trim the enforcer contract. (#611)
- [x] W3.6 Build metadata in one `_build` record on each resource. (#620)
- [x] W3.7 Ring 0 without the rule registry. (#613)
- [x] W3.8 Diagnostics: scorecard errors raised as records, change ids in
  `id` only, guard-natured rules moved to `validation.*`, one owner for
  "runs as root", flags that serve one rule removed. (#612)
- [x] W3.9 `helm.nix` split, one wrapper, one "comes from Helm" signal. (#609, #616)
- [x] W3.10 Availability: say what is core, keep spread and disruption
  budgets in the plugin, one owner of the default. (#620)
- [x] W3.11 The quota check moves to `eval/`; `kix.usage` stays in vocab. (#610)
- [x] W3.12 One module for the reservation rules of `mergeGuarded`,
  `mergeEnv`, and `mergeArgs`; one route builder in `kix.expose`. (#607)

### Wave 4: documents

- [x] W4.1 Rewrite `architecture.md` as a short map, with detail moved into
  file headers. Update the skills and reference pages the waves touched. (#622)

## 3. Decisions taken

- **Refusals have an end date or are marked permanent.** An `error` record
  now sets `remove-in` when it refuses an old form, or `permanent = true`
  when its check stays. `change-records.py due` lists the overdue ones, and
  `release` refuses while any is listed (#617). The 30 refusals overdue for
  0.13 were removed (#619). K4476 and K9179 stay until 0.14, because they
  guide projects still on 0.9 through the upgrade.
- **The Helm connections warning is removed, not widened.** Moving
  `library.helmConnectionsUnverified` to the per-workload chart marker would
  have fired for Cilium in 62 test clusters with no fix to offer. Every chart
  workload already gets the cautious edge analysis, so the warning and
  `meta.isHelm` are gone, and a setting that names the warning fails with
  `[K9719]` (#616).
- **Chart workloads skip the selector check when they have no
  `matchLabels`.** Kubernetes allows a Job with no selector, so the shared
  pod pipeline (`checkAndSealWorkload`) checks the selector only when there
  is one (#614).
- **Availability levels and `cluster.topology.*` are core.** Packages read
  the level and `failureDomainKeys`, so both are part of the package
  contract. The plugin keeps only spread and PodDisruptionBudget derivation.
  A hook records what it derived with `marks`, which only its own processor
  reads. A workload whose own spread matches the derived spread no longer
  gets an automatic budget, which is a `silent` change (#620).
- **The sealed resource has a public surface and one `_build` record.**
  `rawSelector` and `_warnings` stay public, because packages read them
  (#620).
- **Consumer ingress goes through the network-policy enforcer.** Instance
  `platformIntents` is removed (`[K4799]`). Turning on the plugin for one
  direction is a `silent` change, and the record says to set
  `networkPolicy.directions = "both"` (#611).
- **Follow-ups not done here are in `housekeeping/`** (#621). Two need a
  decision: whether cluster checks go through the processor checks channel,
  and whether cloud identity is applied through the hook contract. The live
  checks of the network-policy changes on a real cluster are in
  `2026-12-16-netpol-plugin-changes-untested-on-live-cluster.md`.
