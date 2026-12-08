# 191: Report every config change a cluster needs in one run

**Status:** Parked (8 December 2026)
**Related:** `../80_structured_diagnostics.md` (proposed "collect, then throw once"; the collection half shipped), `../168_0_10_cleanup.md` (the `kix-error/1` contract)

Design doc. Open questions for the maintainer are marked **Q**.

## Why it is parked

The maintainer weighed option B's cost against what it buys and parked it.

- **A rebuild takes seconds.** `kix export homelab-kind` (282 objects) took 7 to 8 seconds after a source change, and about 2 seconds with nothing changed. Five retries on three clusters cost a couple of minutes of builds. What cost the user was five rounds of reading an error, fixing it, and running again.
- **It helps only an upgrade that hits several breaking changes at once.** Breaking changes should grow rarer as Kix nears 1.0.
- **It costs a lot and adds a new failure.** About 40 refusal sites need a stand-in each, and every future refusal needs one too. A record that never reaches the collector lets a build pass with the old form still in place.

Option A2 is not worth building either, since a skipped rebuild saves seconds.

What shipped: point 4 of option B. A missing `meta.name` is now reported in the same build as a `meta.warnings` that is not an attribute set.

Come back to this doc if upgrade reports keep asking for every error in one run, or if builds of real clusters turn out to take minutes.

## Problem

A user moved a project from Kix 0.11.0 to 0.12.1 with `kix upgrade`. One of its three clusters needed five config changes:

1. `scorecard.rules` selected renamed rules from `kix.rules` (and `scorecard.levels` named old rule names, `[K7580]`).
2. A `scope.mkCRD` call did not set `controller` (`[K2788]`).
3. A `scope.mkCRDRef` call did not set `controller` (`[K2788]`).
4. A package declared `meta.warnings` in the old form, and after that fix it also needed `meta.name`.
5. A `CiliumNetworkPolicy` selected pods that only an operator creates, so it needed `kix.run/operand-of` (`[K7410]`).

Each `kix upgrade` run showed one of them. The user fixed it, ran again, and waited for all three clusters to rebuild, five times over. They expected one run to list everything, as `kix check` lists every scorecard finding.

## How errors leave the library today

### One error, or a list thrown once

`kix/lib/core/error.nix` builds every error. `fail` (`error.nix:244`) throws one record or a list. `failAll` (`error.nix:258`) throws a list with the cluster's name. Either way the text ends with one `kix-error/1 {...}` line that holds every record as JSON (`error.nix:182-199`). The CLI reads that line (`cli/kix-core/src/eval/library_error.rs:38`) and prints `cluster 'prod' has N problems:` followed by each one (`library_error.rs:59-80`). So the wire format already carries many errors. Nothing needs to change there.

### Two ways a refusal is raised

**Collected.** Most cluster-level problems are records in a list, which is thrown once at the end of the cluster's evaluation:

- Each instance's failed assertions (`meta.nix:407-410` turns `meta.warnings` and `meta.name` shape problems into assertions; also `meta.scope`, `meta.unsafe`, version ranges).
- The cluster's extra assertions (`kix/lib/eval/cluster.nix:1528-1545`): scorecard settings (`cluster.nix:1308`, which carries `[K7580]` and `[K1272]` from `scorecard.nix:1104-1140`), cross-resource validation (`cluster.nix:1151`, which carries `[K7410]`), Pod Security, quotas, warnings raised to errors, and `holdsData`.
- `meta.collectClusterDiagnostics` (`meta.nix:560-581`) concatenates the lot and calls `failAll` once.

Doc 80 proposed this "collect, aggregate, throw at cluster assembly" model, and this half of it is in place.

**Thrown on the spot.** Everything else calls `fail` (or `scope.fail`) where it finds the problem, and the throw ends the evaluation:

- Refusals of removed or changed arguments in builders: `[K2788]` missing `controller` (`kix/lib/core/resource.nix:1297`, called at `resource.nix:1621`), `[K4732]` `mkSecret` `hash`, `[K9375]`, `[K5421]`, `[K2669]` in `kix/lib/scope/builders.nix`, and about 30 more `fail { id = ...; }` sites across `kix/lib` and `kix/packages`.
- Package warning naming: `packageWarnings.namer` (`kix/lib/core/package-warnings.nix:135-190`) throws when a package's warning names a `rule` that `meta.warnings` does not declare. Each instance forces its warnings early (`kix/lib/eval/instance.nix:972-973`), so this fires before any collected check.
- The chain of cluster checks (`cluster.nix:1602-1611`): `_instancePinsCheck`, `_refTargetsCheck`, `_depsKeysCheck`, `_extraDepsCheck`, `_rolesValidation`, `_roleBindingsCheck`, `_defaultLimitsCheck`, `_annotationDomainsCheck`, and hook checks. Each runs in turn with `builtins.seq`, and each throws alone. The collected `assertionCheck` comes last (`cluster.nix:1612`).
- Plain Nix errors in the user's own code. Selecting a renamed rule as `kix.rules.architecture.unsafeGrants` fails with `attribute 'unsafeGrants' missing`. That error carries no `kix-error/1` line and no change id.

### Why only one surfaces

Nix stops at the first `throw` it forces, and it forces things in an order the user cannot see. `builtins.tryEval` cannot help collect them: it catches `throw` and `assert` only, and it returns `{ success = false; }` without the message. Doc 80 reached the same conclusion (`80_structured_diagnostics.md:434`).

So the five errors arrived in forcing order:

- A plain Nix error or a `fail` in the scorecard settings or `kix.rules` selection.
- `[K2788]` from `mkCRD`, thrown while building the instance. Its sibling `mkCRDRef` call had the same problem, but the first throw hid it.
- The `namer` throw for the undeclared warning name. Once `meta.warnings` had the new form, `nameProblems` (`package-warnings.nix:42-51`) asked for `meta.name`. That check only runs when `meta.warnings` is already a non-empty attribute set, so it could not report alongside the shape problem.
- `[K7410]`, which is collected, but only after every instance builds.

Three of the five are refusals of a removed or changed form. The library knows the fix for each and could have kept going. The other two (`K7410`, `K7580`) are already collected. They surfaced late only because a thrown refusal came first.

### What `kix check` does

`kix check` (`cli/kix-cli/src/commands/check.rs`) lists many scorecard findings and many SOPS findings because both are data. The scorecard runs in Nix and returns findings as JSON. The SOPS check runs in Rust. An evaluation error in `kix check` has the same one-throw limit as in `kix upgrade`. The same fix helps both.

### How `kix upgrade` builds

`Run::build_all` (`cli/kix-cli/src/commands/upgrade/run.rs:313-370`) runs `kix export <cluster>` once for each cluster, one after another. It records each failure and goes on, so the run already reports one error for each failing cluster. That is option A from the brief, and it is already done.

On the next run, `walk` (`phases.rs:171-186`) drops the failed step and runs it again. `build_all` then rebuilds every cluster, including the two that already built at that version. That waste, multiplied by five, is what the user felt.

When a step fails, `stopped_at` (`phases.rs:189-232`) also prints every `error` change record of the releases the step moved through, and marks those that name a package the project uses. The user did see all five changes listed, but among every other error record of 0.12, with nothing to say which applied to their cluster.

## Options

### A. Keep going across clusters

Already in place (`run.rs:344-365`). It buys nothing more for one cluster with five problems.

**A2. On a resumed run, build the clusters that failed first.** If any of them still fails, stop and report, and leave the clusters that passed alone. Rebuild the rest only once the failing clusters pass, because the user's fix may have touched shared code.

- Cost: small. It is one change to `build_all`'s order and a stop condition, plus one line in the output ("2 clusters built at this step on the last run and were not rebuilt").
- Buys: each retry costs one cluster's build instead of three.
- Does not fix the real problem: the user still needs five runs.

**A3. Build the clusters in parallel.** This is a bigger change to wall time on large projects, but it costs memory. Each evaluation of a big cluster can use several GB. **Q1:** worth a `--jobs` flag, or leave it?

### B. Collect refusals the library can recover from

Give the library a second way to refuse: record the error and carry on with a stand-in value. The record joins the collected list, and the cluster throws every record together at the end, as `failAll` does now. This is the "deferred" error from doc 80, plus the two things doc 80 left open: what value the evaluation continues with, and how the record reaches the collector.

#### What changes

1. **A refusal with a stand-in.** A new helper, `scope.refuse { id; message; fix; ... } standIn`, returns `standIn` and attaches the record. The stand-in is the value the library would use if the user had written the new form in the most neutral way:

   | Refusal | Stand-in |
   |---|---|
   | `[K2788]` `mkCRD`/`mkCRDRef` without `controller` | `controller = null` |
   | `[K4732]` `mkSecret` `hash` | ignore `hash` |
   | `meta.name` missing, or `meta.warnings` in the old form | the shared default warning name (`package-warnings.nix:defaultName`) |
   | Package warning with an undeclared `rule` (`namer`) | the shared default warning name |
   | Old rule name in `kix.rules` | a rule that reports nothing |

2. **A path to the collector.** Nix has no side effects, so a record must ride on a value that the collector visits. Resources already carry `_warnings` (`resource.nix:773`), and `instance.nix:438-454` gathers them from every part. Add `_refusals` beside it, gathered the same way into `_diagnostics.failedAssertions`. The cluster already throws those via `collectClusterDiagnostics`.

3. **Fold the check chain into the list.** Turn each `_xCheck` in `cluster.nix:1602-1611` into a function that returns records, and append them to `extraAssertions`. Then a bad pin and a bad dependency key report together.

4. **Split checks that hide each other.** `nameProblems` should report a missing `meta.name` whatever form `meta.warnings` has.

5. **Old names in `kix.rules`.** Keep each renamed rule under its old name as a stand-in that reports nothing and carries a `[K7580]` refusal naming the new rule. Remove the stand-ins in the release that drops the old names' refusals.

#### Where `refuse` must not be used

A stand-in is safe only when it cannot cause a false error later. `controller = null` changes only deploy order, which the build never reaches. A stand-in for a missing Service name would trigger selector and reference errors that a correct fix would not. In such cases, keep `fail`. The rule for authors: use `refuse` for a removed or renamed form whose new form has a neutral default. Use `fail` for anything else.

A refusal attached to a value that the collector never visits would disappear, and the build would pass with the old form in place. That is worse than one error at a time. Two guards:

- `refuse` attaches only to resources and instance results, which the collector always walks. A builder that returns something else, such as a `mkCRDRef` handle that is not a part, must put the record on a resource it also returns, or use `fail`. **Q2:** is the `mkCRDRef` marker resource always a part of the instance? If not, `K2788` on `mkCRDRef` stays a `fail` in the first stage.
- A library test builds a cluster for each `refuse` site with only that site's old form, and asserts that the build fails with that id.

#### Cost

- One helper and one gathered field (`_refusals`), modelled on `_warnings`. Small.
- Converting each refusal site: about 40 sites, each a one-line change once the stand-in is chosen. They can move in batches, starting with the ids an upgrade hits (removed options from the last two minor releases).
- Folding the check chain: medium. Each check must return records instead of throwing. Some, such as `_rolesValidation`, do `deepSeq` on an index whose construction can itself throw. Those stay as they are until their builders use `refuse`.
- Plain Nix errors in user code (type errors, missing attributes the library does not own) still stop at the first one. B does not reach them.
- Evaluation does more work on a broken cluster, because it builds to the end. A passing build costs the same.

#### What B buys

For this user: one run would have shown K7580 with the new rule names, both K2788 sites, the warning name, `meta.name`, and K7410. That covers all five, in one list, from one `kix export`. `kix check`, `kix build`, `kix plan`, and every other command get the same list, since all of them evaluate the cluster the same way.

### C. CLI retries with the failing instance stubbed out

After an error that names an `instance`, the CLI would evaluate again with that instance replaced by an empty stub, to find the next error.

- Each retry is a full evaluation. Five errors means five evaluations inside one run, which saves the user's typing but not their time.
- Stubbing an instance changes the graph. Its dependents lose their `deps` and fail with errors that do not exist in the real config. Telling these apart from real errors needs a heuristic.
- Errors without an `instance` (cluster settings, scorecard, plain Nix errors) cannot be stubbed.
- It needs an override path into the cluster definition, which no user needs.

Rejected. It is the retry-and-heuristic kind of fix that `CLAUDE.md` "Fixing bugs" warns against.

### D. Evaluate each instance on its own

The library would expose each instance's result as its own attribute. The CLI would then evaluate them separately, with one process each, or with a tool that evaluates attributes in parallel and keeps each error. That would give one error for each instance.

- An error in a dependency repeats in every dependent, so the CLI must remove duplicates by id and instance.
- Still one error per instance. This user's K2788 pair would come out as one.
- Kix ships only itself, so a separate evaluator would have to join the release archive.
- Cluster-level checks still need the whole-cluster evaluation.

Not recommended. It costs more than B and finds less.

### E. Say which error records apply before building

`kix upgrade` already lists every error record of the releases it steps through. A record could carry a way to detect the old form in the user's files, such as a text pattern. That is a heuristic over Nix source, and it misses forms built by functions. Not recommended. B gives the same list from the evaluation itself.

## Recommendation

Do B, with A2 as the quick first step.

1. **A2 now (CLI, small).** On a resumed `kix upgrade`, build the clusters that failed first. Stop if any still fails. Rebuild the rest once they pass. Print how many clusters were skipped. No library change. The change record is `changed`.
2. **`refuse` and `_refusals` (library).** Add the helper and the gathered field. Convert the refusals of removed forms from 0.11 and 0.12 first: K2788 (`mkCRD`, and `mkCRDRef` if Q2 allows), K4732, the `namer` throw, `meta.name`/`meta.warnings` shape, and old names in `kix.rules`. Add a test cluster with all of these old forms, and assert that one evaluation reports every id.
3. **Fold the check chain (library).** Make the `cluster.nix:1602-1611` checks return records into `extraAssertions`.
4. **Convert the remaining `fail { id = ... }` sites** where a neutral stand-in exists. Document the `refuse` versus `fail` rule in `kix/lib/architecture.md` and the `package-authoring` skill, so new refusals use `refuse` by default.

Stage 2 alone would have turned this user's five runs into one. If Q3 rejects stand-ins under old `kix.rules` names, it is two: the first stops at the plain Nix error, and the second lists the other four.

Each stage changes what the user sees when a build fails, but no build that passes. A failing build now lists more errors. Record the stages as `changed`, not breaking. **Q4:** the JSON on the `eval` row of `kix check -o json` gains more records in `errors`. Programs already have to read a list there, so this needs no schema change. Confirm.

## Open questions

- **Q1.** Parallel cluster builds in `kix upgrade` (A3): worth a flag, given the memory cost?
- **Q2.** Is the `mkCRDRef` marker resource always a part the collector walks? If not, keep `fail` there until it is.
- **Q3.** Old names in `kix.rules`: is it acceptable to keep a reporting-nothing stand-in under each old name for one minor release? The alternative is the plain Nix error users get now.
- **Q4.** More records on the `eval` row of `kix check -o json`: confirm no schema change.
- **Q5.** Should `kix upgrade` mark which error change records match an id in the build's errors? Once B lands, every refusal carries its change id, so the list after a failed step could put the matching records first. It could also drop the "check whether this applies to you" wording for those.
