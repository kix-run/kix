# 183a: Diagnostic levels, the build plan

**Status:** Plan. Not started.
**Related:** `183_diagnostic_levels.md` (the design and its decisions).

Four pull requests, in this order, all for 0.12. Each leaves `main` working and releasable. Steps 1 to 3 only add. **Step 4 is the one breaking change.**

Every step ends with the same three checks, called "the usual checks" below:

- `nix build .#checks.x86_64-linux.kix-lib-tests --extra-experimental-features pipe-operators` succeeds.
- `nix run .#kix -- check homelab-kind` passes.
- `scripts/change-records.py check` passes, and `scripts/copy-pass` has run on the new text.

## Step 1. Names and the registry

**Changes**
- New `kix/lib/rules/registry.nix`: every name with its class (`policy` or `guard`) and built-in level. The 29 rules are read from `kix/lib/rules/*.nix`. The file adds the `library.*`, `references.*`, `podSecurity.*`, and `scorecard.unusedAcceptance` entries, and a table of old names.
- `kix/lib/core/error.nix`: add `rule` to `fields`, with a `fieldProblem` case that refuses a name the registry lacks. `warningFor` requires `rule`.
- Give a name to each warning: the sites in `kix/lib/meta.nix` (`constraintDiagnostics`), `kix/lib/eval/cluster.nix` (`windowWarnings`, `dnsWarnings`, hook warnings), `kix/lib/scope/`, `kix/lib/core/resource.nix`, and the 11 `warnings =` fields in packages. A package's own warning takes the name `library.packageWarning` unless it sets one.
- `kix/lib/eval/validate.nix`: each of the 25 failures carries `rule = "references.<name>"`. `kix/lib/eval/pod-security.nix` the same with `podSecurity.level`.
- `cli/kix-core/src/eval/library_record.rs`: `LibraryRecord` gains `rule`, and `describe` prints it before the message. Regenerate `cli/kix-cli/schema/`.
- The `[K7580]` check in `kix/lib/eval/cluster.nix` (`scorecardOverrideAssertions`) stays as it is. Add the nearest known name to its `fix` text.

**A user sees** a name before every warning and every reference-check failure. Nothing changes level.

**Change record:** `changed`, with `library` and `cli` fields. No id.

**Tests**
- New `kix/lib/tests/units/diagnostic-names.nix`: every registry name is unique; every rule in `kix.rules` is in the registry; a warning record without `rule` fails; each validation check's failure names a `references.*` entry (extend the cases in `kix/lib/tests/validate.nix`).
- `kix/lib/tests/source-lines.nix` style scan: no `warnings = [` entry in `kix/packages` or `kix/lib` is a bare string.
- Rust: the `library_record.rs` tests read a record with and without `rule`.

**Docs and skills:** `reference/validation-checks.mdx` (a name column beside the number), `reference/scorecard-and-rules.mdx` (the registry and the `library.*` list), `reference/package-anatomy.mdx` (a warning's `rule` field), `kix/lib/architecture.md`, and `package-authoring` and `package-review` (a warning needs a name).

**Housekeeping closed:** none. `trace-only-library-warnings-stay-hidden` stays open: the Cilium `lib.warn` needs its own interface decision.

**Done when** the usual checks pass and `nix eval --impure --expr '(import ./kix/lib/tests { }).tests.diagnostic-names-registry-is-complete'` prints `true`.

## Step 2. The acceptance mechanism and the `kix check` output

**Changes**
- `kix/lib/rules/*.nix`: each per-container finding sets `container`. `kix/lib/scorecard.nix` `mkFinding` copies `container` and adds `kind` from the resource.
- `kix/lib/scope/builders.nix` (`mkWorkload` and the other `mk*` builders) and `kix/lib/core/resource.nix`: an `accept` argument, validated when the object is built (known rule, policy class, built-in level below `error`, `reason` set). It is kept beside the object and never written into the manifest. `kix/lib/helm.nix` `importChart`: `accept."<Kind>/<name>"`.
- `kix/lib/scorecard.nix`: a new `applyAcceptances` that marks a matching finding `accepted = { by; reason; }` and returns one `scorecard.unusedAcceptance` finding for each entry that matched nothing. `evaluateManifestRules` and `evaluatePackageRules` call it. `buildScorecardReport` adds `summary.accepted` and `rulesOff`. `scorecardToWarnings` leaves accepted findings out.
- Grants: the five rules in `kix/lib/rules/security.nix` and `architecture.nix` that read `holdsGrant` in `appliesTo` now run for a package that holds the grant, and their findings are marked `accepted.by = "grant"` with the description from `kix/lib/unsafe.nix`. `meta.unsafe` keeps its syntax, its registry, and its validation. `architecture.unsafeGrants` stays.
- `kix/package-eval.nix`: expose each package's findings as data, so that a test can read them.
- `cli/kix-cli/src/commands/check.rs`: `list_findings` prints the summary line and the `-v` list; `to_sarif` writes `suppressions`; the JSON response carries the new fields. New flag `--fail-on <info|warning|error>` in `cli/kix-cli/src/cli.rs`. Regenerate `check.schema.json` and `cli_surface.snap`.

**A user sees** `accept` available on builders, one new summary line, accepted findings under `-v`, and `kix check --fail-on warning`. No object changes.

**Change record:** `added`, with `library` and `cli` fields. No id. The Change kind check must report no changed manifest. If it reports one, `accept` leaked into an object.

**Tests**
- New `kix/lib/tests/units/scorecard-accept.nix`: an accepted finding is marked and counted; an entry without a reason, with an unknown rule, with a guard, or with an `error`-level rule fails the build, each with a control that passes; an unused entry yields `scorecard.unusedAcceptance`; a chart entry matches by `Kind/name`; the manifest with and without `accept` is identical.
- One test per grant: a package with `meta.unsafe = [ "run-as-root" ]` and a root container has one finding accepted by grant and none listed.
- Rust: `check.rs` tests for the summary line, the `-v` list, SARIF `suppressions`, and the exit status of `--fail-on`.

**Docs and skills:** `reference/resources-and-out.mdx` (`accept`), `reference/helm-and-imports.mdx`, `reference/scorecard-and-rules.mdx` (finding fields, accepted findings, `scorecard.unusedAcceptance`), `how-to/policy-ci-and-compliance/run-kix-check-sarif-in-ci.mdx` and `fail-the-build-on-scorecard-findings.mdx` (`--fail-on`), `cli/README.md`, `kix/lib/architecture.md`, `ROADMAP.md`. Skills: `package-authoring` (when to accept and how to word the reason), `package-review` (items M10 and M11, and a new item: an acceptance states an upstream fact and names the version), and `kix-migration` (the scorecard section).

**Housekeeping closed:** `package-eval-hides-per-package-scorecard-findings`.

**Done when** the usual checks pass and `kix check homelab-kind -o json` shows `summary.accepted` equal to the number of grant-covered findings, with no `scorecard.unusedAcceptance`.

## Step 3. The package sweep

**Changes** (packages only, no library code)
- Add `accept` entries, each with an upstream fact as its reason, where a housekeeping entry records a finding the author cannot fix: cert-manager, tailscale, openebs, mayastor, and zfs-localpv (`reliability.hasProbes`); descheduler and others that follow upstream (`reliability.boundedResources`); zfs-localpv, mayastor, and ingress-nginx (`security.readOnlyRootfs`); cilium on its `importChart` call (`architecture.consistentPortNames`).
- Make the every-package check fail on `scorecard.unusedAcceptance`, through the findings step 2 exposed.

**A user sees** fewer warnings from `kix check`, and a higher accepted count.

**Change record:** `changed`, naming the packages. No id. No manifest changes.

**Tests:** the every-package check (`cargo test -p kix-cli --test commands_test -- --ignored flake_checks_evaluate_with_helm`) with the new unused-acceptance assertion.

**Docs and skills:** the pattern table in `package-authoring` (line citations for one native example and one chart example).

**Agent instructions pass.** Agents write and update most packages, so the sweep ends with a read of every instruction an agent follows when it does: the `package-authoring`, `package-review`, and `kix-migration` skills, and `.github/bump/brief.md`. Step 2 adds the reference text. This pass uses what the sweep taught and checks that each file answers these questions where an agent meets them:

- When does a package accept a finding, and when does it fix the cause instead?
- What does a good reason say? It states an upstream fact and names the version.
- Where does the `accept` entry go, and how does the agent find the rule's name?
- What does the agent do when an update makes an acceptance unused, or brings a new finding?
- What does a reviewer refuse? An acceptance with no upstream fact, or one that hides a finding the package could fix.

Done when a fresh agent, given only the `package-authoring` skill and a chart that trips a rule, writes a correct `accept` entry or fixes the cause, and `kix check` reports no unused acceptance.

**Agent instructions pass.** Agents write and update most packages, so the sweep ends with a read of every instruction an agent follows when it does: the `package-authoring`, `package-review`, and `kix-migration` skills, and `.github/bump/brief.md`. Step 2 adds the reference text. This pass uses what the sweep taught and checks that each file answers these questions where an agent meets them:

- When does a package accept a finding, and when does it fix the cause instead?
- What does a good reason say? It states an upstream fact and names the version.
- Where does the `accept` entry go, and how does the agent find the rule's name?
- What does the agent do when an update makes an acceptance unused, or brings a new finding?
- What does a reviewer refuse? An acceptance with no upstream fact, or one that hides a finding the package could fix.

Done when a fresh agent, given only the `package-authoring` skill and a chart that trips a rule, writes a correct `accept` entry or fixes the cause, and `kix check` reports no unused acceptance.

**Housekeeping closed:** `bounded-resources-warns-on-deliberate-cpu-limit-gap`, `has-probes-cannot-accept-upstream-without-health-endpoint`, `vendored-charts-reuse-one-port-name`, `zfs-localpv-plugins-have-no-probes`, `zfs-localpv-node-plugin-writable-rootfs`, `mayastor-containers-have-no-probes`, `mayastor-node-agents-run-with-writable-rootfs`, `ingress-nginx-controller-root-filesystem-writable`.

**Not closed by this plan.** These are rule fixes or new rules, from doc 176 and doc 147: `graceful-shutdown-rule-asks-for-the-default`, `selector-coherence-warns-forever-on-cycle-breaks`, `annotation-domains-match-exactly`, `lib-rules-carry-monitor-operator-semantics`, `host-access-without-pod-security-level`, `no-rule-flags-an-image-without-a-digest`.

**Done when** the usual checks pass, and `kix check homelab-kind` lists no `reliability.hasProbes`, `reliability.boundedResources`, `security.readOnlyRootfs`, or `architecture.consistentPortNames` warning that one of the closed entries describes.

## Step 4. The admin settings (the breaking step)

**Changes**
- `kix/lib/modules.nix` (the `scorecard` submodule): typed options `levels`, `exceptions`, and `maxDefaultLevel`. Remove `ruleOverrides` and `maxSeverity` and leave a refusal for each that prints the new change id and the new option.
- `kix/lib/scorecard.nix`: replace `resolveEffectiveSeverity` and `capSeverity` with one resolver that follows the order in doc 183 section 5.3, including `honorPackageAcceptances`, the reason rule, and the error for two entries of equal reach that disagree. The four `evaluate*Rules` functions lose `ruleOverrides` and `maxSeverity`.
- `kix/lib/eval/instance.nix:678-706` and `kix/lib/eval/cluster.nix:743-768` pass the new config. `libraryWarnings` in `cluster.nix` runs each warning through the resolver: `off` and accepted ones leave the list, and one at `error` becomes an assertion.
- `kix/lib/vocab/default.nix` (`scorecard.effectiveSeverity`) reads the new options. Its arguments do not change.
- `scorecardOverrideAssertions` in `cluster.nix`: `[K7580]` now covers `scorecard.levels` names and `scorecard.exceptions` rule patterns, and suggests the nearest name or the new name of a renamed rule. Update `changes/scorecard-unknown-override-refused.md` to name the new options.
- `clusters/test-clickhouse.nix`, `clusters/test-pins.nix`, `flake.nix`, and `kix/package-eval.nix` move to the new options.

**What an existing cluster must change.** The table in doc 183 section 6 is the upgrade text. In short: each `ruleOverrides.byRule` entry becomes a `scorecard.levels` entry, each `byNamespace` and `byOwner` entry becomes a `scorecard.exceptions` entry, `maxSeverity` becomes `maxDefaultLevel`, and every entry that lowers a level or turns a rule off gains a `reason`. A cluster that set a rule to `error` under the default cap had a warning and now has a failing build.

**A user sees** a build error on the old options that names the new ones, for example:

```text
[K....] scorecard.ruleOverrides was replaced by scorecard.levels and scorecard.exceptions.
  Fix: move byRule."reliability.hasProbes".severity = "error" to scorecard.levels."reliability.hasProbes" = "error". The upgrade notes for 0.12 list every form.
```

**Change records:** one `error` record with a new id from `scripts/change-records.py next-id`, with `library` and `packages` fields. Both refusals print that id. Its text is the upgrade table. One `added` record for `levels`, `exceptions`, and levels on library warnings. The Change kind check will show the base's clusters failing with the new library, which is the expected finding for an `error` record.

**Tests**
- Replace the override cases in `kix/lib/tests/default.nix` (`t27*`) and `kix/lib/tests/units/netpol-standard.nix:855`, `immich.nix:378`.
- New `kix/lib/tests/units/scorecard-levels.nix`: each row of the precedence order; a lower level without a reason fails; an explicit `error` fails the build under the default cap; two equal entries that disagree fail; an exception whose pattern matches no rule fails with `K7580`; a setting on a `references.*` name fails; `honorPackageAcceptances = false` returns an accepted finding to its level; a library warning set to `off` leaves `kix-warnings.json`; each old option fails with the new id.

**Docs and skills:** `reference/cluster-configuration.mdx`, `reference/scorecard-and-rules.mdx` (the override section), the how-to pages `override-scorecard-severity.mdx`, `disable-scorecard-rules.mdx`, and `fail-the-build-on-scorecard-findings.mdx`, the scorecard tutorial and the scorecard-levels concept page, `kix-migration` (line 850, the scorecard paragraph), `package-review`, `ROADMAP.md`. Then archive docs 183 and 183a as the skill says.

**Housekeeping closed:** none new. Theme 9 of the review is closed apart from the rule fixes listed under step 3.

**Done when** the usual checks pass, a cluster with `scorecard.ruleOverrides.byRule."reliability.hasProbes".enabled = false` fails `kix check` with the new id in the message, and the same cluster with `scorecard.levels."reliability.hasProbes" = { level = "off"; reason = "test"; }` passes and prints "1 rule off".
