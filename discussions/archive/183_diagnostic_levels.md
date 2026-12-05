# 183: Suppress, demote, and promote what Kix reports

**Status:** Built, merged 2026-12-05, for 0.12. Build plan: `183a_diagnostic_levels_build_plan.md`. What stayed open is in `ROADMAP.md`, under "Open design questions".
**Related:** `176_housekeeping_design_read.md` (section 6, the package author's half), `153_packages_reading_scorecard_policy.md` (a package that reads a rule's level), `80_structured_diagnostics.md` (the record a warning or error is carried in), `archive/60_scorecard_rules_design.md` (the rule and override model in use today), `housekeeping/reviews/2026-12-04.md` (theme 9).
**Code:** `kix/lib/scorecard.nix`, `kix/lib/rules/`, `kix/lib/core/error.nix`, `kix/lib/eval/validate.nix`, `kix/lib/unsafe.nix`, `kix/lib/modules.nix:819-893`, `cli/kix-cli/src/commands/check.rs`, `scripts/change-records.py`.

## Terms

- **Diagnostic**: anything Kix reports about a cluster definition: an error, a warning, or a note.
- **Finding**: a diagnostic that Kix works out after it has built the objects. The build has a result with or without it. A scorecard rule produces findings.
- **Level**: how loud a finding is. Today the levels are `info`, `warning`, and `error`.
- **Accept**: to say that one known finding on one object is expected, and why.
- **Scorecard**: the 29 policy rules in `kix/lib/rules/`, such as `reliability.hasProbes`.
- **Validation checks**: the 26 always-on checks in `kix/lib/eval/validate.nix` that look for broken references between objects.
- **Change id**: an id such as `K1895`. It names one breaking change in `CHANGELOG.md`.

## 1. The problem

Kix prints the same known exceptions on every build. cert-manager's controller has no readiness endpoint upstream. descheduler leaves out a CPU limit because upstream sets none. Nine packages select a headless Service by a literal selector to break an evaluation cycle. Each prints a warning in every cluster, so a new finding is hard to see. Theme 9 of the housekeeping review has 15 open entries on this and has been open for three reviews.

The maintainer asked for more than a fix to those entries: a way for a cluster admin to silence a warning, to turn an error into a warning, and to turn a warning into an error. He assumed every warning and error has a code. Section 2 shows that most do not. Section 4 records what he decided.

## 2. Kix as it is

### 2.1 Five kinds of diagnostic, and which have a stable name

| Kind | Where | How many | Stable name? |
|---|---|---|---|
| Library error | `fail` and `scope.fail` (`core/error.nix`), thrown where a value cannot be computed | About 510 call sites: 254 in `kix/lib`, 256 in packages, contracts, and modules. 10 raw `throw`. | 48 sites set an `id`. The rest have none. |
| Assertion | A failed check collected after the build: package `assertions`, Pod Security (`eval/pod-security.nix`), the 26 validation checks, scorecard findings at `error` | About 138 `assertion =` sites, plus the 25 checks | Validation checks have a number in the docs only. The message does not carry it. Four checks print `[K1895]`. |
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
| `meta.unsafe = [ "run-as-root" ]` (`unsafe.nix`) | Package author | Five security rules, whole package | The rule skips the package. The `architecture.noUnsafeGrants` rule lists every grant at `info`. | In the registry, per grant. The package gives none. |
| `kix.untrackedRef`, `kix.run/operand-of`, `scorecard.knownAnnotationDomains` | Either | One reference, one object, or one domain | Satisfies one check by stating a fact | No |
| `--force-conflicts`, `--skip-orphan-check`, `KIX_ALLOW_DOWNGRADE`, `KIX_ALLOW_WITHDRAWN` | Person at the terminal | One deploy refusal each | Proceeds past the refusal | No |

What is missing:

- Nothing targets one instance, one object, or one container. The narrowest admin target is a namespace.
- A package cannot say anything about a warning-level rule on its own objects.
- No override takes a reason.
- `ruleOverrides` has the type `attrsOf anything` (`modules.nix:869`), so a misspelt field or pattern is ignored. A `byRule` entry for a rule that does not exist is ignored on main today and fails with `[K7580]` once the pending small-fix batch merges (`housekeeping/2026-11-29-removed-scorecard-rule-overrides-ignored.md`).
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
- **Stale detection against several configurations.** TypeScript advises the plain "ignore" where a line fails under one compiler version and passes under another. A Kix package is built with many configs, so the same care applies (section 5.2).

## 4. Decisions

The maintainer decided these on 2026-12-04. The first four are his own answers. He took the draft's recommendation for the rest.

| # | Decision | Why |
|---|---|---|
| D1 | Only advice can be changed: the scorecard rules and the library's warnings. An error raised where Kix cannot produce a value stays an error. The 26 validation checks and the Pod Security check cannot be relaxed in this version. The CLI's own warnings and deploy refusals are out. | It follows what the code can do (section 2.4). A deploy refusal needs a decision at the moment of the deploy. |
| D2 | A reason is required whenever the result is less strict than the default: an accepted finding, `off`, or a lower level. A stricter setting needs none. | A reviewer needs the reason, and it is written once. |
| D3 | An accepted finding is not listed by default. One line counts them ("23 findings accepted, 1 rule off"), `-v` lists them, and JSON and SARIF always carry them with who accepted and why. | Silence that can still be audited. |
| D4 | Both halves ship in 0.12 as one release with one breaking change: the package author's acceptance and the cluster admin's settings. | Kix has few users yet, so one break now costs less than two later. |
| D5 | Every finding has a dotted name, such as `reliability.hasProbes`. One registry lists every name, its class, and its default level, and a test fails a warning that has no name. Change ids keep their one job. | A name tells the reader what it is. A number would collide with change ids. |
| D6 | A setting that names an unknown rule fails the build and suggests the nearest name. A renamed rule stays in the registry so that the error can give the new name. | An override that stops working unnoticed is the 0.10 case. |
| D7 | One level setting with four values: `off`, `info`, `warning`, `error`. | One field is easier to read than `severity` plus `enabled`. |
| D8 | A level the admin writes is used as written. The cap applies only to a rule's built-in level. | The cap protects a cluster from a new rule in a new Kix. An admin's own choice is not that case. |
| D9 | A package author accepts a finding on the call that builds the object, naming the rule, the container when the rule is per container, and the reason. For a chart, the entry sits on the `importChart` call, keyed by object. | The statement sits beside the thing it excuses and can read config. |
| D10 | The admin's explicit setting wins over a package's acceptance. A package may accept a rule whose built-in level is `warning` or `info`. A rule whose built-in level is `error` still needs one of the five registered `meta.unsafe` grants. | A strict cluster must be able to see what packages waved through. |
| D11 | The admin can target a rule, a package owner, a namespace, an instance, an object, and a container. The most specific entry wins. Two entries of equal reach that disagree are an error. | Today's narrowest target is a namespace, and overlap resolves by attribute order. |
| D12 | An acceptance that matches no finding is reported as a warning, `scorecard.unusedAcceptance`. There are no expiry dates. | Kix evaluates without a clock. An unused entry is the signal that matters. |
| D13 | `kix check --fail-on warning` changes the exit status and nothing else. | Levels stay in one checked-in place. The run decides how strict to be. |

### 4.1 Three points the draft left open, now settled

**Library warnings do not become scorecard rules. They share the scorecard's names, levels, and report.** A scorecard rule is a function over finished objects. A library warning is raised inside the code that knows the fact, such as "Kix skipped this version check because the dependency reports no version". Rewriting 33 warnings as rules over objects would lose that knowledge or copy it. So a warning keeps its call site and gains a required name in the `library.*` group. Kix resolves its level through the same function as a rule's, and the same summary counts it. There are two sources and one path for names, levels, acceptances, and output. A warning raised to `error` fails the build as a rule's finding does.

**`kix plan` and `kix deploy` do not list scorecard findings.** They show what will change in the cluster. A finding is about the definition, and `kix check` is the command that reports on the definition. A finding at `error` already stops the build before any plan. The two commands keep printing library warnings as today, now with names and without the ones set to `off` or `info`.

**The option stays `scorecard`.** The rule definitions, the on switch, and the docs pages already use the name, and one option with every setting is easier to find than two. Library warnings appear in it as `library.*` names. `scorecard.enable = false` still turns the rules off and leaves library warnings at their built-in levels.

## 5. The design

### 5.1 Names and classes

`kix/lib/rules/registry.nix` lists every name. Each entry has a class and a built-in level.

| Group | Source | Class | Can change level | Can be accepted |
|---|---|---|---|---|
| `architecture.*`, `security.*`, `reliability.*`, `governance.*` | The 29 scorecard rules, and rules a cluster adds in `scorecard.rules` | Policy | Yes | Yes |
| `library.*` | The library's warnings, about 33 | Policy | Yes | By the admin, per instance |
| `scorecard.unusedAcceptance` | An acceptance that matched nothing | Policy | Yes | No |
| `validation.*`, `podSecurity.*` | The 26 validation checks and the Pod Security check | Guard | No | No |

A guard has a name so that its message, the docs, and JSON agree, and so that moving one to "may be accepted per object" later is a one-line change. A setting that names a guard fails the build and says that the check cannot be changed.

### 5.2 What a package author writes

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

`accept` never reaches the manifest, so adding one changes no object. An entry with no `reason`, with an unknown rule, with a guard, or with a rule whose built-in level is `error` fails the build. The last error names the `meta.unsafe` grant to use. The grants keep their syntax and meaning. A finding that a grant covers joins the accepted list with `by = "grant"` and the registry's description as the reason.

A package's acceptance can match in one cluster and not in another when the finding depends on config. The author writes it under the same condition as the thing it excuses. The test that evaluates every package fails on `scorecard.unusedAcceptance`, so the author sees a stale entry before a user does.

### 5.3 What a cluster admin writes

```nix
scorecard = {
  levels = {
    "reliability.hasProbes" = "error";
    "governance.hasOwner" = { level = "off"; reason = "One team runs this cluster."; };
    "security.readOnlyRootfs" = { level = "warning"; honorPackageAcceptances = false; };
    "library.noDnsInstance" = { level = "off"; reason = "The platform team runs DNS outside Kix."; };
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
  maxDefaultLevel = "warning";
};
```

- `levels.<rule>` sets one rule for the whole cluster. The value is a level, or a set with `level`, `reason`, and `honorPackageAcceptances`. The name is exact.
- `exceptions` is a list. Each entry names a `rule` (exact, or a prefix pattern that must match at least one rule) and any of `owner`, `namespace`, `instance`, `object`, and `container`. It sets `level`, or `accept = true`. An entry must name at least one target besides the rule.
- Both options have a declared type, so a misspelt field is an error.
- `maxDefaultLevel` (default `warning`) caps built-in levels only. It replaces `maxSeverity`.

Kix picks a finding's level in this order, and the first that applies wins:

1. The most specific `exceptions` entry that matches. Reach is ranked container, object, instance, namespace, owner.
2. The package's `accept`, or a `meta.unsafe` grant, unless `honorPackageAcceptances = false` for the rule.
3. `levels.<rule>`.
4. The rule's built-in level, capped at `maxDefaultLevel`.

A reason is required at steps 1 and 3 when the level is lower than the built-in one, and for every acceptance.

### 5.4 What `kix check` prints

```text
TOOL       RESULT  DETAILS
eval       pass    212 manifests evaluated
scorecard  pass    0 errors, 3 warnings, 6 info

  warning  reliability.boundedResources  apps/web Deployment/web container 'web': no memory limit
  warning  library.k8sVersionOutsideWindow  cluster 'prod' sets k8sVersion to 1.36. ...
  ...
  23 findings accepted (20 by packages, 1 by grant, 2 by this cluster), 1 rule off. Run with -v to list them.
```

With `-v`:

```text
  accepted  reliability.hasProbes  cert-manager/cert-manager Deployment/cert-manager container 'cert-manager-cainjector'
            by package cert-manager: cainjector v1.21 serves /metrics only, and no health endpoint.
  off       governance.hasOwner
            by this cluster: One team runs this cluster.
```

A stale acceptance:

```text
  warning  scorecard.unusedAcceptance  cert-manager/cert-manager Deployment/cert-manager
           accepts reliability.hasProbes for container 'cert-manager-cainjector', and that rule reports nothing there. Remove the entry.
```

`kix check --fail-on warning` exits 1 when any finding at `warning` or above is listed. Accepted findings never count.

### 5.5 What JSON and SARIF carry

`kix check -o json` and `kix-scorecard.json` gain fields and lose none:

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

`accepted.by` is `package`, `grant`, or `cluster`. `severity` is the level the finding would have without the acceptance. The report gains `rulesOff`, a list of `{ rule, reason }`, and `summary.accepted`. A record in `kix-warnings.json` gains `rule` and `severity`.

In SARIF, an accepted finding carries `suppressions: [{ kind, status: "accepted", justification }]`, with `kind` `inSource` for a package or a grant and `external` for the cluster. GitHub code scanning does not document that it reads this field. `kix check -o sarif` therefore keeps accepted findings out by default and includes them with `-v`.

## 6. What an existing cluster must change

One release, 0.12, carries one breaking change with one change id. The build refuses each old option and names the new one.

| Today | In 0.12 |
|---|---|
| `scorecard.ruleOverrides.byRule.<r>.severity = "info"` | `scorecard.levels.<r> = { level = "info"; reason = "..."; }` |
| `scorecard.ruleOverrides.byRule.<r>.severity = "error"` | `scorecard.levels.<r> = "error"`. It now fails the build without raising the cap. |
| `scorecard.ruleOverrides.byRule.<r>.enabled = false` | `scorecard.levels.<r> = { level = "off"; reason = "..."; }` |
| `scorecard.ruleOverrides.byNamespace.<ns>.<rule>.severity = s` | `scorecard.exceptions = [ { rule = "<rule>"; namespace = "<ns>"; level = s; reason = "..."; } ]` |
| `scorecard.ruleOverrides.byOwner.<o>.<rule>.severity = s` | The same entry with `owner = "<o>"` |
| `scorecard.maxSeverity = "error"` | `scorecard.maxDefaultLevel = "error"` |
| `scorecard.ruleDefaults.severity` | Unchanged |
| `scorecard.rules`, `scorecard.enable`, `scorecard.knownAnnotationDomains` | Unchanged |
| `meta.unsafe` in a package | Unchanged |
| `kix.scorecard.effectiveSeverity` in a package | Unchanged for callers. It reads the new options. |

An override for a rule that does not exist already fails with `[K7580]`. That error moves to `scorecard.levels` and `scorecard.exceptions` and keeps its id.

Everything else adds: names in messages, the `accept` argument, the summary line, the new JSON fields, and `--fail-on`.

The rule fixes that doc 176 lists are separate work and can ship at any time: graceful shutdown accepting the Kubernetes default, the selector rule accepting the cycle-breaking handle, and annotation domains matching by suffix. They remove findings that should not be reported at all.

## 7. Build plan

`183a_diagnostic_levels_build_plan.md` has the four steps: names, the acceptance mechanism, the package sweep, and the admin settings. Only the fourth breaks anything.

## 8. Left for later, on evidence

- Per-object acceptance for single validation checks.
- Names for the CLI's own warnings, so that JSON readers can match them.
- Expiry dates on acceptances.
- A view in `kix diff` of the acceptances a pull request adds.

### 8.1 Open question, to settle before step 4

A package outside this repository cannot register a name of its own. Its warning is reported as `library.packageWarning`, or under another `library.*` name it sets. An admin who wants to silence one such warning in step 4 can only target `library.packageWarning` for that instance, which silences every warning of the package. Decide before step 4 whether a package may declare names, and where they register.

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
