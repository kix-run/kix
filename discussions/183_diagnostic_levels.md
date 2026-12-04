# 183: Suppress, demote, and promote what Kix reports

**Status:** RFC/Draft. First draft, awaiting the maintainer's decisions (section 4).
**Related:** `176_housekeeping_design_read.md` (section 6, the package author's half), `153_packages_reading_scorecard_policy.md` (a package that reads a rule's level), `80_structured_diagnostics.md` (the record a warning or error is carried in), `archive/60_scorecard_rules_design.md` (the rule and override model in use today), `housekeeping/reviews/2026-12-04.md` (theme 9).
**Code:** `kix/lib/scorecard.nix`, `kix/lib/rules/`, `kix/lib/core/error.nix`, `kix/lib/eval/validate.nix`, `kix/lib/unsafe.nix`, `kix/lib/modules.nix:819-893`, `cli/kix-cli/src/commands/check.rs`, `scripts/change-records.py`.

## Terms

- **Diagnostic**: anything Kix reports about a cluster definition: an error, a warning, or a note.
- **Finding**: a diagnostic that Kix works out after it has built the objects. The build has a result with or without it. A scorecard rule produces findings.
- **Level**: how loud a finding is. Today the levels are `info`, `warning`, and `error`.
- **Accept**: to say that one known finding on one object is expected, and why.
- **Scorecard**: the 29 policy rules in `kix/lib/rules/`, such as `reliability.hasProbes`.
- **Validation checks**: the 25 always-on checks in `kix/lib/eval/validate.nix` that look for broken references between objects.
- **Change id**: an id such as `K1895`. It names one breaking change in `CHANGELOG.md`.

## 1. The problem

Kix prints the same known exceptions on every build. cert-manager's controller has no readiness endpoint upstream. descheduler leaves out a CPU limit because upstream sets none. Nine packages select a headless Service by a literal selector to break an evaluation cycle. Each prints a warning in every cluster, so a new finding is hard to see. Theme 9 of the housekeeping review has 15 open entries on this and has been open for three reviews.

The maintainer asked for more than a fix to those entries: a way for a cluster admin to silence a warning, to turn an error into a warning, and to turn a warning into an error. He assumed every warning and error has a code. Section 2 shows that most do not.

## 2. Kix as it is

### 2.1 Five kinds of diagnostic, and which have a stable name

| Kind | Where | How many | Stable name? |
|---|---|---|---|
| Library error | `fail` and `scope.fail` (`core/error.nix`), thrown where a value cannot be computed | About 510 call sites: 254 in `kix/lib`, 256 in packages, contracts, and modules. 10 raw `throw`. | 48 sites set an `id`. The rest have none. |
| Assertion | A failed check collected after the build: package `assertions`, Pod Security (`eval/pod-security.nix`), the 25 validation checks, scorecard findings at `error` | About 138 `assertion =` sites, plus the 25 checks | Validation checks have a number in the docs only. The message does not carry it. Four checks print `[K1895]`. |
| Library warning | A record in `diagnostics.warnings`, written to `kix-warnings.json` (`eval/cluster.nix:970-979`) | About 22 sites in `kix/lib` and 11 `warnings =` fields in packages | None. One `lib.warn` remains outside the record path (`packages/experimental/cilium/netpol-rules.nix:292`). |
| Scorecard finding | `kix/lib/rules/*.nix`, run by `scorecard.nix` | 29 rules: 12 architecture, 10 security, 4 reliability, 3 governance | Yes. Every finding carries `category.ruleName`. |
| CLI error or warning | Rust, `cli/` | 366 `#[error(...)]` variants and about 94 places that print a warning | 41 distinct change ids. Warnings have none. |

The ids that have been "flying around" are change ids. `core/error.nix:36` says so: "`id` is a change record id". `scripts/change-records.py next-id` picks four random digits, and `check` fails when two records share an id or when an unreleased `error` record's id appears nowhere in `kix/` or `cli/` (`changes/README.md:57-77`). 76 records carry one. A change id says "this refusal exists because of that breaking change". It does not name the diagnostic. Two different refusals from one change share an id, and an error that was never part of a breaking change has none.

So by count, about one error in ten has an id, and no warning has one. The only diagnostics with a name that identifies them are the 29 scorecard rules.

### 2.2 What can be overridden today

| Mechanism | Who writes it | Target | What it can do | Reason? |
|---|---|---|---|---|
| `scorecard.ruleOverrides.byRule.<rule>` | Cluster admin | One rule, whole cluster, exact name | `enabled = false`, or set `severity` | No |
| `scorecard.ruleOverrides.byOwner.<pattern>.<rulePattern>` | Cluster admin | Packages by `meta.owner`, prefix patterns | Set `severity` | No |
| `scorecard.ruleOverrides.byNamespace.<pattern>.<rulePattern>` | Cluster admin | Namespaces, prefix patterns | Set `severity` | No |
| `scorecard.maxSeverity` (default `warning`) | Cluster admin | Every rule | Caps every finding. At the default, no finding fails a build. | No |
| `scorecard.enable = false` | Cluster admin | Every rule | Turns the scorecard off | No |
| `meta.unsafe = [ "run-as-root" ]` (`unsafe.nix`) | Package author | Five security rules, whole package | The rule skips the package. The `architecture.unsafeGrants` rule lists every grant at `info`. | In the registry, per grant. The package gives none. |
| `kix.untrackedRef`, `kix.run/operand-of`, `scorecard.knownAnnotationDomains` | Either | One reference, one object, or one domain | Satisfies one check by stating a fact | No |
| `--force-conflicts`, `--skip-orphan-check`, `KIX_ALLOW_DOWNGRADE`, `KIX_ALLOW_WITHDRAWN` | Person at the terminal | One deploy refusal each | Proceeds past the refusal | No |

What is missing:

- Nothing targets one instance, one object, or one container. The narrowest admin target is a namespace.
- A package cannot say anything about a warning-level rule on its own objects.
- No override takes a reason.
- `ruleOverrides` has the type `attrsOf anything` (`modules.nix:869`), so a misspelt or removed rule name is ignored. `housekeeping/2026-11-29-removed-scorecard-rule-overrides-ignored.md` records the case from 0.10.
- When two patterns in one section match, Kix takes the first in attribute order (`scorecard.nix:121`).
- Raising a rule to `error` does nothing unless `maxSeverity` is also `error`.
- The validation checks, library warnings, and library errors have no level setting of any kind.

### 2.3 Where diagnostics are shown

- `kix check` prints two rows, `eval` and `scorecard`, with counts. It lists `warning` and `error` findings and lists `info` findings only with `-v` (`check.rs:127-176`). `-o json` and `-o sarif` carry the findings.
- `kix build`, `kix plan`, `kix diff`, and `kix deploy` print the library's warnings (`output.rs:134`). The plan document has a `warnings` list (`plan.schema.json:1980`). None of them shows scorecard findings.
- The build writes `kix-scorecard.json` and `kix-warnings.json`.
- A disabled rule leaves no trace. Its `check` never runs (`scorecard.nix:252`), and no output says it was off. A demoted finding shows its new level with no sign that it was changed. The SARIF output has no `suppressions`.

### 2.4 Which errors can never be demoted

The code already draws the line, in the way an error is raised.

- **Thrown errors** (`fail`, `throw`) happen where Kix needs a value and cannot make one: an unknown option, a missing dependency, a quantity that does not parse. There is no build to continue with. These stay errors. Refusals of a removed option belong here too.
- **Assertions and findings** are judged after the objects exist. Kix could finish the build without them. Only these can have a level.

Among the second group, two classes differ by what happens if the build goes on:

- **Guards.** The object would be rejected by Kubernetes, or would do nothing: a Service that selects no pod, a custom resource applied before its CRD, two objects with one name. The validation checks and the Pod Security check are guards.
- **Policy.** The object works, and someone prefers it otherwise: no probe, no CPU limit, a writable root filesystem. The scorecard rules and most library warnings are policy.

## 3. What other tools do

| Tool | Where the setting lives | Narrowest target | Levels | Reason | Stale entries detected | Suppressed stays visible | Fixed |
|---|---|---|---|---|---|---|---|
| Rust lints [1] | Attribute next to the code, `[lints]` in `Cargo.toml`, or a flag | One expression | `allow`, `expect`, `warn`, `force-warn`, `deny`, `forbid` | Optional `reason = "..."`. Clippy can require it. | Yes: `#[expect]` warns when the lint no longer fires, and unknown or renamed lint names are reported | No | Compiler errors. `forbid` blocks a later `allow`. `--cap-lints` caps every lint in a dependency. |
| ESLint [2] | Config file, or a comment next to the code | One line | `off`, `warn`, `error` | Optional text after `--`. A plugin can require it. | Yes: unused disable comments are reported by default, and leftover entries in the suppressions file fail the run | The suppressions file records them | `noInlineConfig` turns comments off |
| staticcheck, golangci-lint [3] | Comment next to the code, or config | One line | On or off. golangci-lint's `severity` only labels the output. | staticcheck requires it. `nolintlint` can require it. | staticcheck by default, `nolintlint` when configured | No | Compile errors |
| Checkov, Trivy [4] | Comment in the resource, a flag, or an ignore file | One resource | Pass, fail, skipped. `--soft-fail-on` and `--hard-fail-on` pick what fails the run. | Optional | No. Trivy entries can carry an expiry date. | Checkov lists an inline skip as `SKIPPED` with its comment, and `--skip-check` removes the check from the output. Trivy has `--show-suppressed`. | None |
| Sentinel, Conftest [5] | Policy set, central | One policy | `advisory`, `soft-mandatory`, `hard-mandatory`. Conftest: `warn`, `deny`, plus `exception` rules. | No reason field. A soft-mandatory override needs a named permission. | No | Conftest counts exceptions in its summary | Sentinel's `hard-mandatory` |
| kube-linter, Polaris [6] | Annotation on the object, or config | One object. Polaris: one container. | kube-linter: on or off. Polaris: `ignore`, `warning`, `danger`. | kube-linter: the annotation's value is the reason | No | No | None |
| Kyverno, admission policy, Pod Security [7] | Objects in the cluster, central | A named resource, or a namespace | Kyverno: `Audit` or `Enforce` per rule. Admission policy: `Warn`, `Audit`, `Deny` per binding. Pod Security: `warn`, `audit`, and `enforce` side by side, each with a pinned version. | No field for one | No | Kyverno's policy reports list an excepted resource as `skip` with the exception's name | The Pod Security checks themselves |
| NixOS [8] | The system configuration | One package by name | Warning or assertion, set by the module author | No | An insecure-package permit names the exact version, so it lapses on an upgrade | No. The refusal prints the exact line to add. | Assertions |
| GCC, Clang [9] | Flags, or pragmas next to the code | A region of code | Off, warning, error per named warning: `-Wno-x`, `-Werror=x`, `-Wno-error=x` | No | No | No | Errors. Warnings in system headers are hidden by default. |
| SARIF [10] | An interchange format | One result | n/a | `justification` | n/a | A suppressed result stays in the file, with `kind` (`inSource` or `external`) and `status` | n/a |

Sources are listed in section 9.

### 3.1 Patterns that recur

1. **Two places, two jobs.** A central file sets how strict each rule is. A note next to the code accepts one finding. Rust, ESLint, Go, and Checkov all have both. They differ in question: "how much do we care about this rule here" and "this one case is fine".
2. **Named rules.** Every tool that lets users change levels gives each rule a name, and newer tools prefer words to numbers (Clippy, ESLint). Hard errors keep numbers for lookup (`E0308`, `TS2322`) and cannot be configured.
3. **A reason next to the exception.** Tools began with a bare "ignore" and later added a reason, then a rule that requires it (Rust `reason`, Clippy `allow_attributes_without_reason`, staticcheck, `nolintlint`).
4. **"Expect" beats "allow".** An exception that complains when it matches nothing removes itself from the code base. Rust added `#[expect]`, TypeScript added `@ts-expect-error`, ESLint and ruff report unused directives.
5. **Promotion is as common as demotion.** `-Werror=x`, `deny`, and ESLint `error` exist for teams that want a stricter build than the default.
6. **Three steps to enforcement.** Kubernetes policy tools all have a mode that reports without blocking (`Audit`, `Warn`), so a rule can be watched before it is enforced.
7. **A level the user cannot go below.** `forbid`, `hard-mandatory`, `noInlineConfig`, and compiler errors mark what local code may not override.
8. **Quiet for code you do not own.** Cargo caps lints in dependencies and compilers hide warnings in system headers, because the reader cannot fix them. Kix's vendored charts are the same case.
9. **Suppressed is recorded.** SARIF keeps a suppressed result with its reason. Checkov prints `SKIPPED`, Conftest counts exceptions, and Kyverno's reports list them.
10. **The level can belong to the place a rule is applied.** An admission policy binding and a Pod Security namespace label set the level per scope, so one rule is strict in production and loose in a sandbox.
11. **The refusal prints its own remedy.** nixpkgs refuses an insecure package and prints the exact configuration line that permits it.

### 3.2 Known failure modes

- **Exceptions outlive their cause.** The code is fixed and the "ignore" stays, then hides the next real finding. Every mature tool added unused-exception detection for this.
- **Blanket disables.** A rule turned off for a whole project to silence three cases. Tools answer with a narrow target, a required reason, and a rule against unscoped exceptions (`nolintlint` `require-specific`).
- **Renamed codes.** When a rule's name changes, old exceptions stop matching and say nothing. rustc and ruff keep a table of old names and report their use.
- **A level that differs between machines.** `-Werror` in shared build files breaks the build for anyone with a newer compiler. Cargo caps lints in dependencies for this reason [11]. The level belongs in one checked-in place, and "fail on warnings" is a choice of the run (`--max-warnings`).
- **A new rule that breaks every user on upgrade.** Rust ships a new lint at `warn` and raises it later, with a named "future incompatible" group.
- **Silent off.** A disabled rule that leaves no trace cannot be audited. Checkov's `--skip-check` erases the check from the report, where its inline skip keeps it.
- **A setting that changes nothing.** golangci-lint's `severity` labels output and never changes the exit status. Kix's `severity = "error"` under the default cap is the same trap.
- **Exceptions with no reason and no end.** Polaris, Kyverno, and Gatekeeper exemptions take no reason and none detects a stale one, so they become permanent.
- **Stale detection against several configurations.** TypeScript advises the plain "ignore" where a line fails under one compiler version and passes under another. A Kix package is built with many configs, so the same care applies (Q11).

## 4. Questions to answer

Each has options, their cost, and a recommendation.

**Q1. What may be changed at all?**
- A. Everything Kix reports. Costs: about 460 errors need a name, and a demoted thrown error has no build to continue with.
- B. Findings only (section 2.4): scorecard rules, library warnings, and, with limits, guards. Thrown errors stay fixed.
- Recommend B. It follows what the code can do.

**Q2. How is a diagnostic named?**
- A. Give every one a number, such as `K0412`. Costs: collides with change ids, and a number tells the reader nothing.
- B. A dotted name per rule, as the scorecard has: `reliability.hasProbes`, `references.serviceSelectsPods` (today "check 4"), `library.noDnsInstance`. Change ids keep their one job. One registry file lists every name, its class (guard or policy), and its default level. A test fails a warning with no name.
- Recommend B. About 60 names to add: 25 checks and about 33 warnings.

**Q3. What happens to a name nobody knows?**
- A. Ignore it, as today. B. Warn. C. Refuse the build and give the nearest name. A renamed rule stays in the registry as an old name that the error points from.
- Recommend C. This is the rule Kix already has for removed options, and it closes the 0.10 case.

**Q4. Which levels exist?**
- A. Keep `info`, `warning`, `error`, and `enabled = false`.
- B. `off`, `info`, `warning`, `error` as one setting.
- Recommend B. One setting per rule is easier to read than two fields.

**Q5. Does an explicit `error` need `maxSeverity = "error"` too?**
- A. Yes, as today. An admin who promotes one rule must also lift the cap, which turns every error-level rule on at once.
- B. No. The cap applies to a rule's built-in level only. A level the admin wrote is used as written.
- Recommend B. The cap exists so that a new Kix version cannot fail a build with a new rule. An admin's own choice is not that case.

**Q6. Where does a package author accept a finding?**
- A. In `meta`, as a list for the whole package. Cost: far from the object, and it cannot read config.
- B. On the builder call that makes the object, naming the rule, the container when the rule is per container, and the reason. For a chart, on the `importChart` call, keyed by object. Doc 176 settled on this.
- C. As an annotation on the object. Cost: it ships to the cluster.
- Recommend B.

**Q7. Is a reason required?**
- A. Never. B. For every setting. C. Whenever the result is less strict than the default: an accepted finding, `off`, or a lower level. A stricter setting needs none.
- Recommend C. A reason is cheap to write once and is what a reviewer needs.

**Q8. Whose word wins: the package's or the cluster's?**
- A. The package's acceptance is final. Cost: an admin with a strict policy cannot see what packages waved through.
- B. The admin's explicit setting wins. Order: the admin's entry for that object, then the package's acceptance, then the admin's level for the rule, then the rule's default. An admin can also say "do not honor package acceptances for this rule".
- Recommend B. It is the `forbid` and `noInlineConfig` pattern. The five `meta.unsafe` grants stay as they are for rules that default to `error`: a package may accept a warning-level rule, and needs a registered grant for an error-level one.

**Q9. How narrow can the admin's target be?**
- A. Rule, owner, namespace, as today.
- B. Add instance, object, and container. One list of entries replaces the three tables. The most specific entry wins, and two entries of equal reach that disagree are an error.
- Recommend B. Findings need two new fields for it, the object's `kind` and the `container`. Both are additions to the JSON.

**Q10. What does an accepted finding look like?**
- A. Gone. B. Listed at `info`. C. Not listed, counted in one line, listed in full with `-v`, and always present in JSON and SARIF with who accepted it and why.
- Recommend C. A rule that is `off` appears in the same count.

**Q11. What catches a stale acceptance?**
- A. Nothing. B. An acceptance that matched no finding is itself a finding, `diagnostics.unusedAcceptance`, at `warning`. C. Also an expiry date.
- Recommend B. Kix evaluates without a clock, so a date would have to be checked by the CLI. Leave C until someone asks.
- One care: a package's acceptance can match in one cluster and not in another, when the finding depends on config. The acceptance sits on the builder call and can read config, so the author states it under the same condition as the thing it excuses. The test that evaluates every package fails on an unused acceptance, so the author sees it before a user does.

**Q12. May a guard be demoted?** (The 25 validation checks and Pod Security.)
- A. Never. B. One object may be accepted with a reason. No rule-wide setting. C. Same as policy.
- Recommend A for the first version, with the class recorded in the registry so that moving one check to B later is a one-line change. The checks already have fact-stating markers (`kix.untrackedRef`, `kix.run/operand-of`) for the real cases.

**Q13. How does CI fail on warnings?**
- A. Only through the cluster definition. B. Also `kix check --fail-on warning`, which changes the exit status and nothing else.
- Recommend B. Levels stay in one checked-in place, and the run decides how strict to be.

**Q14. Are the CLI's own warnings and refusals part of this?**
- A. Yes. B. No. Deploy refusals keep their flags, because each needs a decision at the moment of the deploy.
- Recommend B. Give CLI warnings names later so that JSON readers can match them.

## 5. The shape this recommends

A package author accepts a finding on the object it concerns:

```nix
controller = scope.mkDeployment {
  name = "cert-manager";
  # ...
  accept = [
    {
      rule = "reliability.hasProbes";
      container = "cert-manager-cainjector";
      reason = "cainjector v1.21 serves /metrics only, and no health endpoint.";
    }
  ];
};
```

For a chart:

```nix
chart = scope.importChart {
  # ...
  accept."DaemonSet/cilium" = [
    { rule = "architecture.consistentPortNames"; reason = "The chart names two ports 'health'."; }
  ];
};
```

A cluster admin sets levels and accepts findings in the cluster definition:

```nix
diagnostics = {
  levels = {
    "reliability.hasProbes" = "error";
    "governance.hasOwner" = { level = "off"; reason = "One team runs this cluster."; };
  };
  exceptions = [
    {
      rule = "reliability.*";
      namespace = "preview-*";
      level = "info";
      reason = "Preview environments live for a day.";
    }
    {
      rule = "security.readOnlyRootfs";
      instance = "ingress/ingress-nginx";
      object = "Deployment/ingress-nginx-controller";
      container = "controller";
      accept = true;
      reason = "The controller writes nginx.conf to its root filesystem.";
    }
  ];
  honorPackageAcceptances."security.readOnlyRootfs" = false;
  maxDefaultLevel = "warning";
};
```

`kix check` prints:

```text
TOOL       RESULT  DETAILS
eval       pass    212 manifests evaluated, 1 warning
scorecard  pass    0 errors, 3 warnings, 6 info

  warning  reliability.boundedResources  apps/web Deployment/web container 'web': no memory limit
  ...
  23 findings accepted (21 by packages, 2 by this cluster), 1 rule off. Run with -v to list them.
```

With `-v`, each accepted finding is listed with its reason:

```text
  accepted  reliability.hasProbes  cert-manager/cert-manager Deployment/cert-manager container 'cert-manager-cainjector'
            by package cert-manager: cainjector v1.21 serves /metrics only, and no health endpoint.
```

`-o json` and `kix-scorecard.json` gain fields and lose none:

```json
{
  "rule": "reliability.hasProbes",
  "severity": "warning",
  "defaultSeverity": "warning",
  "kind": "Deployment",
  "resource": "cert-manager",
  "container": "cert-manager-cainjector",
  "accepted": { "by": "package", "reason": "cainjector v1.21 serves /metrics only, and no health endpoint." }
}
```

The report also gains `rulesOff`, a list of `{ rule, reason }`. In SARIF, an accepted finding carries `suppressions: [{ kind: "inSource" | "external", status: "accepted", justification }]`, with `inSource` for a package and `external` for the cluster. GitHub code scanning does not document that it reads this field, so the SARIF output for it may need to leave accepted findings out.

A stale acceptance prints as:

```text
  warning  diagnostics.unusedAcceptance  cert-manager/cert-manager Deployment/cert-manager
           accepts reliability.hasProbes for container 'cert-manager-cainjector', and that rule reports nothing there. Remove the entry.
```

## 6. What changes for existing users

Kix is not public yet, so the clean form costs little.

| Today | After | Kind of change |
|---|---|---|
| `scorecard.ruleOverrides.byRule.<r>.severity` and `.enabled` | `diagnostics.levels.<r>` | `error` record. The build refuses the old option and names the new one. |
| `ruleOverrides.byNamespace` and `byOwner` | Entries in `diagnostics.exceptions` | Same record |
| `scorecard.maxSeverity` | `diagnostics.maxDefaultLevel`, applied to built-in levels only (Q5) | Same record. A cluster that set `byRule.<r>.severity = "error"` under the default cap gets a failing build where it had a warning. That is what it wrote. |
| A misspelt rule name in an override | Build error | `error` record |
| `scorecard.rules`, `scorecard.enable`, `knownAnnotationDomains` | Unchanged | None |
| `meta.unsafe` grants | Unchanged | None |
| `kix.scorecard.effectiveSeverity` (doc 153) | Reads the new options | None for callers |
| `kix check` text | New summary line. Accepted findings leave the default list. | `changed` record |
| JSON and SARIF | New fields only | `added` record |
| Validation check "check 4" in docs | A name in the message and the docs | `changed` record |
| Library warnings | Each gets a name, printed before the message | `changed` record |

Not part of this design: the rule fixes that doc 176 lists (graceful shutdown accepting the Kubernetes default, the selector rule accepting the cycle-breaking handle, annotation domains matching by suffix). They remove findings that should never have been reported and can ship first.

## 7. Phases

1. **Names.** The registry file, a name on every validation check and library warning, the test that keeps it complete, and the refusal of unknown rule names in today's `ruleOverrides`. No new options.
2. **Package acceptance.** `accept` on the builders and on `importChart`, the `kind` and `container` fields on findings, the summary line and `-v` listing, the JSON and SARIF fields, and `diagnostics.unusedAcceptance`. Then clear the theme 9 entries package by package. This phase only adds.
3. **Cluster settings.** The `diagnostics` option replaces `ruleOverrides` and `maxSeverity`, with the change record and the refusal of the old names. Library warnings take levels. `kix check --fail-on`.
4. **Later, on evidence.** Per-object acceptance for single guards (Q12), names for CLI warnings (Q14), expiry dates (Q11), and a view of which acceptances a pull request adds in `kix diff`.

Phases 1 and 2 clear the housekeeping theme. Phase 3 is the admin system the maintainer asked for, and it is the only breaking one.

## 8. Open points this draft does not settle

- Whether library warnings should run through the scorecard as rules, so that there is one path. This draft only gives them names and levels.
- Whether scorecard findings should also print in `kix plan` and `kix deploy`. Today only `kix check` lists them.
- The option name. `diagnostics` is a working name. `scorecard` could keep the options if warnings and checks do not join.

## 9. Sources

1. Rust: https://doc.rust-lang.org/rustc/lints/levels.html, https://doc.rust-lang.org/cargo/reference/manifest.html#the-lints-section
2. ESLint: https://eslint.org/docs/latest/use/configure/rules, https://eslint.org/docs/latest/use/suppressions
3. Go: https://staticcheck.dev/docs/configuration/, https://golangci-lint.run/docs/linters/false-positives/, https://golangci-lint.run/docs/configuration/file/
4. Checkov and Trivy: https://www.checkov.io/2.Basics/Suppressing%20and%20Skipping%20Policies.html, https://trivy.dev/latest/docs/configuration/filtering/
5. Sentinel and Conftest: https://developer.hashicorp.com/sentinel/docs/concepts/enforcement-levels, https://www.conftest.dev/exceptions/
6. kube-linter and Polaris: https://docs.kubelinter.io/#/configuring-kubelinter, https://polaris.docs.fairwinds.com/customization/exemptions/
7. Kubernetes: https://kyverno.io/docs/exceptions/, https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/, https://kubernetes.io/docs/concepts/security/pod-security-admission/
8. NixOS: https://nixos.org/manual/nixos/stable/#sec-assertions, https://nixos.org/manual/nixpkgs/stable/#sec-allow-insecure
9. GCC: https://gcc.gnu.org/onlinedocs/gcc/Warning-Options.html, https://gcc.gnu.org/onlinedocs/gcc/Diagnostic-Pragmas.html
10. SARIF 2.1.0, sections 3.27.23 and 3.35: https://docs.oasis-open.org/sarif/sarif/v2.1.0/os/sarif-v2.1.0-os.html, https://docs.github.com/en/code-security/reference/code-scanning/sarif-files/sarif-support
11. Rust RFC 1193, capping lints in dependencies: https://rust-lang.github.io/rfcs/1193-cap-lints.html
12. Also read: TypeScript `@ts-expect-error` (https://www.typescriptlang.org/docs/handbook/release-notes/typescript-3-9.html), ruff unused and redirected `noqa` (https://docs.astral.sh/ruff/linter/, https://docs.astral.sh/ruff/rules/redirected-noqa/), Gatekeeper (https://open-policy-agent.github.io/gatekeeper/website/docs/violations/), Clippy (https://clippy.rust-lang.org/master/index.html), HCP Terraform policy overrides (https://developer.hashicorp.com/terraform/cloud-docs/policy-enforcement/manage-policy-sets)
