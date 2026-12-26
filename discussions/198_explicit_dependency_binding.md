# 198: Declining a dependency, and who may bind a claim

**Status:** RFC/Draft. Nothing here is built.
**Related:** `132_di_visibility_first_principles.md` (what resolution may reach), `65_passthrough_instances.md`, `197_loki_deployment_modes.md` §7 (on the branch `loki-followups`, where the case came up), housekeeping entries `2026-12-18-optional-dep-cannot-refuse-binding.md` and `2026-12-19-instance-selector-labels-span-package-swap.md` (same branch)

Line numbers refer to `origin/main` at `f3bc49f09` unless a branch is named.

## 1. Problem

Kix fills each dependency argument of a package for the cluster author. An
explicit `deps.<arg>` wins. Otherwise Kix looks for an instance in the
consumer's namespace whose name or alias is the argument's name, then for
one that serves the whole cluster, and then takes the argument's default
(`kix/lib/eval/resolve.nix:1-10`, `:445-531`).

Two things are missing from that model.

1. **A consumer cannot decline.** `deps.<arg> = null` counts as unset
   (`resolve.nix:414`, `kix/lib/eval/auto.nix:266-267`, and the reference
   page `instances-and-composition.mdx:163`). An instance with an optional
   dependency takes whatever answers the name, and the only way to stop it
   is to change the provider.
2. **A provider cannot limit who binds it.** Each consumer resolves on its
   own. A PersistentVolumeClaim answers `storage` for every workload in its
   namespace, and nothing counts how many take it.

Both follow from an instance's name being its identity for resolution, and
often for its Kubernetes objects too (section 7).

## 2. The case

On the branch `loki-followups`, the `loki` package runs several replicas
when it has a bucket, each on a claim from `volumeClaimTemplates`. At
several replicas it refuses a bound `storage` dependency with `[K9368]`, so
that an old claim cannot stay in the definition bound and unused
(`kix/packages/experimental/loki/default.nix:731-737` on that branch, and
doc 197 §7). To make the refusal possible the argument became
`storage ? null` (`:678`), and the package itself refuses a missing claim
at one replica (`[K2838]`, `:723-730`).

The `monitoring` module on that branch wires Loki's claim only at one
replica (`kix/modules/experimental/monitoring.nix:333-339`):

```nix
deps = lib.optionalAttrs (!lokiReplicated) { storage = ref.${ns}.loki-storage; };
```

The module also gives Grafana a claim, in an instance named `storage`
(`:296` on the branch, `:266` on main). At several replicas Loki's `storage`
argument is unset, so Kix resolves it by name, finds Grafana's claim, and
the build fails with `[K9368]` naming a claim Loki never asked for.

Every way out today costs something:

| Way out | Cost |
|---|---|
| `monitoring.grafana.persistence.enabled = false` | Grafana's data lives in an emptyDir, which a pod restart empties |
| Keep Loki at one replica | No replication |
| Rename Grafana's claim instance | The claim's Kubernetes name is its instance name (`persistent-volume-claim/default.nix:147`), so Grafana gets a new, empty volume |

Two things that look like fixes do not help:

- `deps.<arg>.renamedFrom` renames a package's dependency argument
  (`resolve.nix:342-347`, `package-anatomy.mdx:630`). No mechanism renames
  an instance and keeps its objects.
- Renaming Loki's argument to `lokiStorage` was considered and rejected. A
  dependency name states the need (principle 10), and the reference
  already says to prefer `deps.<arg> = ref...` over invented per-instance
  names when several instances provide one thing
  (`instances-and-composition.mdx:302`). Per-consumer names remove the
  shared word that makes wiring automatic.

The module on main already carries the mirror image of this problem. It
gives Loki's claim `aliases = [ "lokiStorage" ]` so that Grafana's optional
`storage` does not bind Loki's claim when Grafana's own is off
(`monitoring.nix:289-296`). The provider is edited because the consumer
cannot decline.

The general form: an instance with an optional dependency, where something
in the namespace (or the cluster, for a role or an import) answers that
name for another purpose. Other examples are an optional `prometheus` on an
instance that should not be scraped, and an optional role one instance
should skip.

## 3. What Kix does today

- **Optional means "has a default".** `discoverBuildDeps` marks an argument
  optional when every `build` function that names it gives it a default
  (`resolve.nix:830-844`). The default is usually `null`.
- **Unbound optional arguments are left out of the call.** Only found
  resolutions reach `build` (`kix/lib/eval/instance.nix:272-274`), so the
  function's own default applies.
- **A plain value is a binding.** Any `deps.<arg>` value that is not a
  `ref` or a list of them is passed to `build` as it is
  (`resolve.nix:438-443`). `deps.<arg> = false` already means "pass
  `false`". The option's type is `attrsOf anything`
  (`kix/lib/modules.nix:240-241`).
- **`deps` keys are checked apart from their values** (`checkDepsKeys`,
  `resolve.nix:241-318`): an unknown key, a renamed one, and any key on a
  `kix.mkImport` instance are refused (`[K3646]` or the rename's id).
- **Only a required dependency creates or switches on an instance.**
  `demandsOf` skips every wired argument and every optional one
  (`auto.nix:262-282`, `:79`).
- **Everything downstream reads bound resolutions.** Ordering, dependency
  links, version checks, and `deps.<arg>.config` injection read the found,
  non-direct resolutions (`instance.nix:278-286`, `:555-581`,
  `resolve.nix:906-920`). `deps.<arg>.assertions` and `.warnings` run only
  when the argument is non-null (`package-anatomy.mdx:627-628`).
- **Two workloads may bind one claim.** `resolveArg` binds the one match in
  the namespace for each requester separately (`resolve.nix:491-492`) and
  keeps no record of other requesters. The only claim-sharing check,
  `[K3658]`, looks at one workload with several replicas
  (`kix/lib/eval/availability.nix:545-611`). We checked on 2026-12-19: a
  scratch cluster with two one-replica Deployments, each with a required
  `storage` argument, and one `persistent-volume-claim` instance named
  `data` with `accessModes = [ "ReadWriteOncePod" ]` built without an error
  or a warning, and both Deployments mounted the claim `data`. On a cluster
  the second pod would stay Pending. With `ReadWriteOnce` both pods start
  when they land on one node, and then write into one directory.

## 4. Constraints

- A fix must not move a claim's Kubernetes name. Data follows the name.
- A dependency name keeps naming the need (principle 10).
- The single-consumer case stays free of wiring: one app, one claim, one
  namespace is the common shape (section 6.3).
- No second place to state wiring. The graph is the model (principle 1),
  and `deps` is where a cluster edits it.
- A refusal names the line to add (principle 6).

## 5. Part 1: a value that binds nothing

### 5.1 Spellings

| Spelling | For | Against |
|---|---|---|
| **A. `deps.<arg> = kix.none`** (a marked value, like `ref`) | Sits where wiring sits. One value per argument, so "bound" and "declined" cannot both be stated. No existing value changes meaning. | One more name on `kix`. |
| B. `deps.<arg> = false` | No new name. | `false` is a legal plain value today (`resolve.nix:438-443`), so its meaning would change with no error for a package that takes a boolean. Reads as a setting, and an agent or a person cannot search for it. |
| C. `unbound = [ "<arg>" ]` beside `deps` | No marked value. A list merges across modules. | Two fields can disagree (`deps.storage = ref...` and `unbound = [ "storage" ]`), which needs a new check for a state A cannot express (principle 5). |
| D. Give `null` this meaning | The spelling people try first. The first `[K9368]` fix text offered it (housekeeping entry of 2026-12-18). | A `silent` break in the worst direction: an optional dependency that resolved through `null` today would lose its binding, and a workload such as Grafana would move to an emptyDir with no error. |

**Recommendation: A.** It is the only spelling that adds no way to
contradict oneself and changes no existing definition. Against the
principles:

- **1:** the cluster edits the graph in `deps`, and declining an edge is an
  edit to the graph like any other.
- **5:** a dependency is bound, declined, or left to resolution. One field
  holds exactly one of the three.
- **6:** the consumer can act where the error points. Today `[K9368]`
  points at Loki and the fix is on Grafana.
- **10:** `storage` stays the name of the need. The cluster, which owns
  the choice of implementation, also owns the choice of "none".
- **11:** the longer form (`kix.none` instead of an absent line) is the one
  that removes the surprise.
- **13:** this is wiring, so it belongs in `deps`. No `meta` key is involved.

On the name: `kix.unbound` could be read as "not bound yet", which is what
an absent line means, and `ref.none` collides with a namespace named `none`.

### 5.2 Behaviour

`kix.none` is an attribute set with its own `_type`, as `ref` is
(`resolve.nix:193`). `resolveArg` handles it before the plain-value branch.

| Meets | Result |
|---|---|
| Optional argument | Not found. `build` gets the argument's default. No lookup by name, alias, or role, and no `optionalDependencyInOtherNamespace` warning (`resolve.nix:508-531`), because the author has chosen. |
| Required argument | Refused, with the message in 5.3. A required argument has no default to fall back on. |
| `availablePackages` and `optional = true` | Nothing is created or switched on. `demandsOf` already skips a wired argument (`auto.nix:275`), and `refsOf` finds no `ref` in the value (`resolve.nix:195-202`), so `auto.nix` needs no change. |
| Contracts | `deps.<arg>.assertions`, `.warnings`, and `.config` do not run, as for any unbound optional argument. `meta.compatibleWith` has no target to compare. |
| `kix.mkImport` as consumer | Refused by the existing `[K3646]` check: an import takes no dependencies. |
| `kix.mkImport` or a role provider as the thing declined | Works, and is the second use: an import serves every namespace (`instances-and-composition.mdx:158`), and today one instance cannot opt out of it. |
| `renamedFrom` | Unchanged. `checkDepsKeys` reads keys, so `deps.<old name> = kix.none` gets the rename refusal. |
| A list (`[ kix.none ]`, or mixed with `ref`) | Refused. A list argument that should be empty takes `[ ]`, which is already passed as a plain value. |
| Two modules, one argument | A definition of `kix.none` and a `ref` for the same argument must fail as two `ref`s do. How `attrsOf anything` merges the two marked sets needs a test (open question 2). |
| Graph, ordering, network policy | No edge, so no ordering, no derived policy, and no link in `kix graph`. This is the same as an unbound optional argument today. |
| Plan | No new field. A change from a binding to `kix.none` shows as the objects that change, such as the volume leaving the pod. |

`kix.none` must be offered to modules as well as cluster definitions. A
module's `kix` is a selected subset (`kix/lib/eval/cluster.nix:114-129`).

The ambiguity refusal for several matches in a namespace
(`resolve.nix:494-500`) gains a fix line for an optional argument:
`deps.<arg> = kix.none;`.

### 5.3 Messages

These are drafts in the shape the `writing-messages` skill asks for. A
reader without context read all three and named the problem and the next
step for each (the skill's cold read). The claim message in 6.4 was
shortened after that read. The skill's fact check against the code cannot
run until the code exists, so both checks run again when this is built.

Required dependency set to `kix.none`:

```
[K....] apps/web (web):
deps.database is kix.none, but this package requires its `database` dependency. Only an optional dependency can be kix.none.
Dependency: database
Fix: Set instances.apps.web.deps.database = ref.<namespace>.<instance>; to name the instance to use, or remove deps.database to let Kix resolve it automatically.
```

`[K9368]` on `loki`. The message stays. The fix loses its sentences about
aliases, copying data, and the module:

```
Fix: If monitoring-system/storage belongs to another workload, add deps.storage = kix.none; to instances.monitoring-system.loki so that Loki takes no claim from the cluster definition. If monitoring-system/storage is Loki's old claim, remove it and any deps.storage that names it from the cluster definition, set storage.size for the new claims, and delete Loki's StatefulSet just before the deploy (kubectl delete statefulset loki -n monitoring-system), because Kubernetes cannot add the new claims to the running pod. If Loki should keep one replica on that claim, set availability = "none" on this instance.
```

### 5.4 What the monitoring module does

```nix
loki.deps.storage = if lokiReplicated then kix.none else ref.${ns}.loki-storage;
```

Grafana's claim keeps the instance name `storage` and its data. A cluster
with the module, a bucket, and Grafana's persistence on builds. The module
can also set `deps.storage = kix.none` on Grafana when its persistence is
off, and drop the `lokiStorage` alias from Loki's claim. Dropping the alias
changes nothing deployed, since an alias is not part of any object.

### 5.5 Should `null` then be refused?

With `kix.none` present, `deps.<arg> = null` is the one spelling that looks
like a decision and is none. Refusing it, with an error that names both
`kix.none` and deleting the line, would remove the trap for good. It breaks
definitions that compute `if cond then ref... else null`. A search of
`clusters/` and `kix/modules/` for `deps.<arg> = null` and
`deps.<arg> = if` found none.
We recommend it as a separate, later step (phase 3), because it is a
breaking change and `kix.none` does not depend on it.

## 6. Part 2: should a claim resolve by name or alias at all?

### 6.1 The question

`persistent-volume-claim` sets `meta.defaultAliases = [ "storage" ]`,
`meta.scope = "namespace"`, and `meta.lifecycle = "stateful"`
(`default.nix:44-46`). So every workload in the namespace with a `storage`
argument takes the claim without saying so, and Kix does not refuse the
second one (section 3). Nine packages in `kix/packages/` take `storage`.
Seven require it: `harbor`, `clickhouse`, `loki` (on main), `immich`,
`tempo`, `filebrowser`, and `vaultwarden`. Two take it optionally:
`grafana` (`default.nix:148`) and `caddy` (`default.nix:209`).
An optional consumer is the dangerous kind, because it changes where it
keeps data depending on what else is in the namespace.

A claim differs from most providers. A database, a gateway, or a
Prometheus is built to have many consumers. A claim has one owner, and a
second consumer writes into the first one's files.

### 6.2 Options

| Option | Effect | Cost |
|---|---|---|
| **1. Keep as is** | None. | Accidental sharing stays possible and unreported. Part 1 lets a careful author avoid it. |
| **2. Drop the default alias** | A claim answers only its instance name and the aliases the cluster gives it. | Closes little: an instance named `storage` still binds by name, and so does one with `aliases = [ "storage" ]`. Those are 33 of the 35 claims in `clusters/` (6.3), and the case in section 2. For an optional consumer the break is `silent`: Grafana would lose its claim and write to an emptyDir. |
| **3. Refuse every claim that is not wired with `ref`** | Sharing cannot happen by accident. | Every existing claim needs a `deps` line. Each cluster definition repeats what the namespace already says. Goes against the constraint in section 4 and takes the shared word out of use for the commonest dependency. |
| **4. Keep resolution, refuse the second automatic consumer** | A claim binds by name or alias to one consumer. More consumers each need `deps.<arg> = ref...`, which is the statement "these share on purpose". | A new check and a way to say which providers it covers. Breaks only definitions that share a claim without saying so. |
| **5. Refuse by access mode only** | A `ReadWriteOncePod` claim mounted by two workloads is refused. | Sound as far as it goes, since Kubernetes allows one pod. It cannot cover `ReadWriteOnce`, where two pods on one node are legal and sometimes wanted (a backup job beside its application). |

Option 4 needs to know which instances have one owner. Choices:

- **Read the kind.** The library treats an instance whose root is a
  PersistentVolumeClaim as single-owner. It needs no new key, but the rule
  lives in the library and a package cannot opt in or out.
- **A `meta` hint**, for example `meta.consumers = "one"`. Principle 13
  limits `meta` to hints that drive Kix's own automatic wiring and bars it
  from carrying values between packages. This hint only says how many
  consumers automatic resolution may give the instance. It sits beside
  `meta.scope`, `meta.roles`, and `meta.defaultAliases`, which steer the
  same code, and no package reads it. `meta.lifecycle = "stateful"` cannot
  be reused: a database is stateful and shared by design.

### 6.3 Migration cost in this repository

Counted with `grep` over `clusters/` and `kix/packages/` on main:

- 35 `persistent-volume-claim` instances in 26 files under `clusters/`.
- 13 are named `storage`. 20 set `aliases = [ "storage" ]` themselves. One
  relies on the default alias alone (`data`,
  `clusters/test-doc-how-tos.nix:95`). One answers another name
  (`ml-cache`, `aliases = [ "modelCache" ]`, `clusters/example.nix:158`).
- No cluster wires a claim with `deps.storage = ref...`. The only such
  line is in the `monitoring` module (`monitoring.nix:300`).
- Nine cluster files use the `monitoring` module, which adds Grafana's
  claim by the name `storage` while Grafana's persistence is on.
- Six files hold more than one of the consuming packages. In each of the
  six, every namespace has one consumer for its claim, so we found no
  in-repo cluster that shares a claim automatically. This was read by eye
  and must be confirmed by running the new check over every cluster
  (phase 2). Definitions outside this repository cannot be counted.

In-repo definitions to change: one claim for option 2 (which closes
neither the 33 others nor the case), all 34 claims that answer `storage`
for option 3, and none found for options 4 and 5.

The how-to page teaches the default alias with this very package
(`use-aliases-and-default-aliases.mdx:14-23`), so options 2 and 3 also
rewrite the first example a reader meets.

### 6.4 Recommendation

**Option 4, with the `meta` hint, and option 5 as a later addition.**

- It is the mirror of a rule Kix already has. Several providers for one
  consumer is ambiguous and refused (`resolve.nix:494-500`). Several
  consumers for a provider with one owner is ambiguous in the same way.
- It turns an invisible fact into one that is either absent or written
  down (principles 5 and 6), and keeps the short form because the short
  form no longer hides anything (principle 11).
- `storage` stays the name of the need, and the common case needs no line
  (principle 10).
- One package is the driver today, so the hint is one `meta` key and one
  check, with no option to configure it per cluster (principle 14).

A `ref` does not count toward the limit. The check runs after resolution,
over the resolutions phase 1 already holds, and reports on the provider:

```
[K....] monitoring-system/storage (persistent-volume-claim):
monitoring-system/grafana and monitoring-system/loki both take this claim through their `storage` dependency, and neither names it in deps.storage. Kix binds a claim automatically to one instance only, so two workloads cannot end up writing to one volume unnoticed.
Fix: If both should share the claim, add deps.storage = ref.monitoring-system.storage; to both. If only one should use it, add deps.storage = kix.none; to the other when its `storage` dependency is optional, or give the other a persistent-volume-claim instance of its own and point its deps.storage at that claim.
```

With this check the case in section 2 would have failed earlier and with
both names in the message. Part 1 is still needed: it is the fix the
message offers.

Option 5 covers what resolution cannot see: a claim named in a raw
manifest or a Helm chart. It belongs beside `[K3658]`, which already reads
claims and their access modes from manifests.

## 7. Related: identity comes from the instance name

The same root shows in three places:

- **Resolution.** An instance answers its own name (`resolve.nix:56`), so
  naming an instance is also publishing it under that word.
- **Objects.** A claim's Kubernetes name is its instance name
  (`persistent-volume-claim/default.nix:147`), so renaming the instance to
  leave resolution moves the data.
- **Selectors.** A workload's selector labels come from the instance name
  alone, so a package that takes over an instance name selects the pods of
  the package it replaces. Its PodDisruptionBudget and topology spread
  count those pods too.

The third is recorded in the housekeeping entry
`2026-12-19-instance-selector-labels-span-package-swap.md` on the branch
`loki-followups`, and this document does not design its fix. A way to
rename an instance and keep its objects would touch all three. Parts 1 and
2 are the smaller answer for the first two: the name stays, and the cluster
says what it binds.

## 8. Migration and change records

Kinds follow `.claude/rules/versioning.md`.

| Change | Kind | Notes |
|---|---|---|
| `kix.none` | `added` (`library`) | Nothing existing changes. Docs: `instances-and-composition.mdx` ("Direct values and `null`", `optional`), the aliases how-to, and the `kix-migration` and `package-authoring` skills. |
| `[K9368]` fix text, `monitoring` module sets `kix.none` | `fixed` (`experimental/loki`, module) | A module cluster with a bucket and Grafana's persistence on goes from failing to building. Lands with or after the `loki-followups` work. |
| Refusal for more than one automatic consumer of a `meta.consumers = "one"` instance | `error`, new id, `permanent = true` | A definition that shares a `ReadWriteOnce` claim may have deployed and run, so this is not a `fixed` record. The message carries the id. Docs: `package-anatomy.mdx` (`meta`), `validation-checks.mdx`, and the `package-review` and `package-authoring` skills. |
| Refusal for a `ReadWriteOncePod` claim mounted by two workloads | `fixed`, new id | The second pod never started, so the definition already failed at deploy. The pull request states this, since the Change kind check cannot tell. |
| Refusal of `deps.<arg> = null` (if taken) | `error`, new id, `permanent = true` | The error names `kix.none` and deleting the line. |

The Change kind check builds only the clusters in `clusters/`, so it
reports nothing for the two refusals if no cluster there shares a claim.
Each needs a unit test with a control beside it, as `replica-placement.nix`
has for `[K3658]`.

## 9. Phases

1. **`kix.none`.** The marked value, the branch in `resolveArg`, the
   required-argument refusal, the surface for modules, tests, and docs.
   Then the `monitoring` module and the `[K9368]` fix text. This unblocks
   the case and stands alone.
2. **One automatic consumer.** `meta.consumers = "one"` on
   `persistent-volume-claim`, the check, and its message. Before merging,
   run it over every cluster in `clusters/` and report what it refuses.
3. **Optional, each on its own decision:** refuse `deps.<arg> = null`, and
   the `ReadWriteOncePod` manifest check.

## 10. Open questions

1. **The name.** `kix.none`, or something narrower such as
   `kix.noDependency`? A short name on `kix` may be wanted for other uses
   later.
2. **Merging.** What does the module system report when one module sets
   `deps.x = kix.none` and another sets a `ref`? It must be an error that
   names both files.
3. **A default that is not `null`.** `kix.none` gives `build` the
   argument's default, whatever it is. Is "none" still the right word for
   `{ cache ? someFallback }`, or should the library refuse `kix.none`
   there?
4. **Should a declined dependency be visible** in `kix graph` or the plan,
   beside "absent"? We lean to no new output until someone needs it.
5. **The hint's name and reach.** `meta.consumers = "one"`, or a boolean?
   Does any provider besides a claim want it now? An `s3-bucket` often has
   one owner but is safe to share.
6. **A consumer that gains an optional `storage` argument** in a package
   update would, under option 4, fail the build in any namespace that
   holds another workload's claim. That is the intended result, and the
   package's change record should say so. Is that an `error` record for
   the package?
7. **Renaming an instance and keeping its objects** (section 7) is not
   designed anywhere. Does it deserve its own document?
