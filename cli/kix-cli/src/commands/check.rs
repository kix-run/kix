use miette::Result;

use crate::cli::{CheckArgs, OutputFormat};
use crate::exit::Exit;
use crate::output::{self, CommandResponse};

use super::CommandContext;
use kix::manifest::keys;

/// One row of `kix check`.
#[derive(serde::Serialize, schemars::JsonSchema)]
pub(crate) struct CheckResult {
    /// What ran: `eval`, `scorecard`, or `sops`. The `sops` row checks each
    /// Secret's SOPS file without decrypting it, and is left out when the
    /// build has no SOPS file.
    tool: String,
    /// `pass`, `fail`, or `skip`.
    result: String,
    /// One line, or the evaluation error.
    details: String,
    /// The scorecard's findings on the scorecard row, and the SOPS file
    /// checks' findings on the sops row. A scorecard finding has `rule`,
    /// `severity`, `defaultSeverity` (the rule's built-in level), `message`,
    /// and where it applies: `namespace`, `instance`, `kind`, `resource`,
    /// and `container`, each null when the finding names none. A library
    /// warning that the cluster's settings lowered to `info` is listed here
    /// too. A finding that a package or the cluster accepts is in
    /// `accepted` and not here. On the eval row, the
    /// Kix library's errors when the evaluation failed, which its details
    /// already show as text, or its warnings when it passed. Errors and
    /// warnings have the same fields, and a warning also has `severity`.
    /// Each has `message`, and may have `id`, `rule`, `instance`, `package`,
    /// `object`, and `fix`. `rule` is the name of the finding, such as
    /// `library.noDnsInstance`. `object` is the Kubernetes object it is about,
    /// with `kind`, `name`, and an optional `namespace`. It names what to
    /// change in one of three fields: `option` is a path in the instance's
    /// `config`, `dependency` is the name of one of the instance's `deps`,
    /// and `clusterOption` is a path in the cluster definition.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    findings: Vec<serde_json::Value>,
    /// On the scorecard row, the findings that a package's `accept` entry
    /// or an accepting entry of the cluster's `scorecard.exceptions`
    /// covers. They are not in `findings`. Each has the fields of a finding
    /// and `accepted`, with `by` (`package` or `cluster`) and `reason`. Its
    /// `severity` is the level it would have without the acceptance.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    accepted: Vec<serde_json::Value>,
    /// On the sops row, how many SOPS files the build names that are not on
    /// this machine, so Kix did not check them. Absent on other rows.
    #[serde(skip_serializing_if = "Option::is_none")]
    not_read: Option<usize>,
    /// On the sops row, how many SOPS files Kix found but did not examine:
    /// a format other than YAML or JSON, a file it could not parse, or one
    /// with no `sops` block. Absent on other rows.
    #[serde(skip_serializing_if = "Option::is_none")]
    skipped: Option<usize>,
    /// On the scorecard row, how many findings the scorecard reports at
    /// each level, and how many are accepted. Absent on other rows.
    #[serde(skip_serializing_if = "Option::is_none")]
    summary: Option<ScorecardSummary>,
    /// On the scorecard row, the rules and library warnings that the
    /// cluster's `scorecard.levels` turns off.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    rules_off: Vec<RuleOff>,
    /// The library's warnings on the eval row, for the text output.
    #[serde(skip)]
    #[schemars(skip)]
    warnings: Vec<kix::eval::library_record::LibraryRecord>,
}

/// The counts of the scorecard row. `errors`, `warnings`, and `info` count
/// the row's `findings`, and `accepted` counts its `accepted` list.
#[derive(serde::Serialize, schemars::JsonSchema, Default, Debug, PartialEq)]
pub(crate) struct ScorecardSummary {
    errors: usize,
    warnings: usize,
    info: usize,
    /// Findings that a package's `accept` entry or the cluster's
    /// `scorecard.exceptions` covers.
    accepted: usize,
}

/// A scorecard rule or library warning that the cluster definition turned
/// off.
#[derive(serde::Serialize, serde::Deserialize, schemars::JsonSchema, Debug, PartialEq)]
pub(crate) struct RuleOff {
    /// Its name, such as `governance.hasOwner` or `library.noDnsInstance`.
    rule: String,
    /// The reason the cluster's setting gives. Absent in a report from a
    /// Kix library whose setting took none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
}

impl CheckResult {
    /// Return the row with the scorecard's counts.
    fn with_summary(mut self, summary: ScorecardSummary) -> Self {
        self.summary = Some(summary);
        self
    }

    /// Return a row with no findings.
    fn row(tool: &str, result: &str, details: String) -> Self {
        CheckResult {
            tool: tool.into(),
            result: result.into(),
            details,
            findings: Vec::new(),
            accepted: Vec::new(),
            not_read: None,
            skipped: None,
            summary: None,
            rules_off: Vec::new(),
            warnings: Vec::new(),
        }
    }
}

/// The rows of `kix check`. JSON and YAML print the bare list.
#[derive(serde::Serialize, schemars::JsonSchema)]
#[serde(transparent)]
pub(crate) struct CheckResponse {
    results: Vec<CheckResult>,
    /// Whether to list `info` findings, accepted findings, and the rules
    /// that are off.
    #[serde(skip)]
    #[schemars(skip)]
    verbose: bool,
}

/// The longest one-line detail kept in the table. Longer ones would stretch
/// every row of the table past the width of a terminal.
const MAX_CELL_CHARS: usize = 80;

impl CommandResponse for CheckResponse {
    fn text(&self) -> String {
        let mut table = comfy_table::Table::new();
        table.load_preset(comfy_table::presets::NOTHING);
        table.set_header(["TOOL", "RESULT", "DETAILS"]);
        // A message of several lines, or one too long for a terminal line,
        // does not fit a table cell, so it goes under the table.
        let mut below = Vec::new();
        for r in &self.results {
            if r.details.contains('\n') || r.details.chars().count() > MAX_CELL_CHARS {
                table.add_row([r.tool.as_str(), r.result.as_str(), "see below"]);
                below.push(r.details.trim_end().to_string());
            } else {
                table.add_row([&r.tool, &r.result, &r.details]);
            }
        }
        let mut text = table.to_string();
        for detail in below {
            text.push_str("\n\n");
            text.push_str(&detail);
        }
        for r in &self.results {
            let listed = match (r.tool.as_str(), r.result.as_str()) {
                ("eval", "pass") => kix::eval::library_record::describe_warnings(&r.warnings),
                ("eval", _) => String::new(),
                _ => list_findings(&r.findings, &r.accepted, &r.rules_off, self.verbose),
            };
            if !listed.is_empty() {
                text.push_str("\n\n");
                text.push_str(&listed);
            }
        }
        text
    }

    fn render(&self, format: OutputFormat) -> Result<String> {
        match format {
            OutputFormat::Sarif => {
                serde_json::to_string_pretty(&self.sarif()).map_err(|e| miette::miette!("{e}"))
            }
            other => output::render(self, other),
        }
    }
}

impl CheckResponse {
    /// Return the findings as SARIF. A failed evaluation gives one finding
    /// for each error, attributed to the check or rule that raised it. An
    /// accepted finding is included only when `verbose`, because a reader
    /// that ignores `suppressions` would show it as open.
    fn sarif(&self) -> serde_json::Value {
        if let Some(failed) = self
            .results
            .iter()
            .find(|r| r.tool == "eval" && r.result == "fail")
        {
            return to_sarif(&eval_failure_sarif(failed));
        }
        let mut findings = Vec::new();
        for r in &self.results {
            let accepted = r.accepted.iter().filter(|_| self.verbose);
            for finding in r.findings.iter().chain(accepted) {
                let mut finding = finding.clone();
                if r.tool == "eval" {
                    finding["rule"] = LIBRARY_WARNING_RULE.into();
                }
                findings.push(finding);
            }
        }
        to_sarif(&serde_json::json!({ "findings": findings }))
    }
}

/// The SARIF rule of the Kix library's warnings, which belong to no
/// scorecard rule.
const LIBRARY_WARNING_RULE: &str = "kix/library-warning";

/// Return the scorecard findings as text, grouped by rule, errors first.
/// One line counts the accepted findings and the rules in `rules_off`.
/// `info` findings, accepted findings, and the rules that are off are listed
/// only when `verbose`.
fn list_findings(
    findings: &[serde_json::Value],
    accepted: &[serde_json::Value],
    rules_off: &[RuleOff],
    verbose: bool,
) -> String {
    let field =
        |f: &serde_json::Value, k: &str| f.get(k).and_then(|v| v.as_str()).map(str::to_string);
    let place_and_message = |f: &serde_json::Value| {
        let place = ["namespace", "instance", "resource"]
            .iter()
            .filter_map(|k| field(f, k))
            .collect::<Vec<_>>()
            .join("/");
        let message = field(f, "message").unwrap_or_default();
        if place.is_empty() {
            message
        } else {
            format!("{place}: {message}")
        }
    };
    let mut groups: std::collections::BTreeMap<(u8, String), Vec<String>> = Default::default();
    let mut hidden = 0;
    for f in findings {
        let severity = field(f, "severity").unwrap_or_else(|| "warning".into());
        let rank = match severity.as_str() {
            "error" => 0,
            "warning" => 1,
            _ => 2,
        };
        if rank == 2 && !verbose {
            hidden += 1;
            continue;
        }
        let rule = field(f, "rule").unwrap_or_else(|| "unknown".into());
        groups
            .entry((rank, format!("{rule} ({severity})")))
            .or_default()
            .push(place_and_message(f));
    }
    let mut out: Vec<String> = groups
        .into_iter()
        .map(|((_, rule), lines)| {
            let mut block = format!("{rule}, {}:", lines.len());
            for line in lines {
                block.push_str("\n  ");
                block.push_str(&line);
            }
            block
        })
        .collect();
    if hidden > 0 {
        out.push(format!(
            "{hidden} info finding(s) not listed; run with -v to list them."
        ));
    }
    let by = |f: &serde_json::Value| field(&f["accepted"], "by").unwrap_or_default();
    if let Some(mut line) = accepted_summary(
        &accepted.iter().map(by).collect::<Vec<_>>(),
        rules_off.len(),
    ) {
        if !verbose {
            line.push_str(" Run with -v to list them.");
        }
        out.push(line);
    }
    if verbose && !accepted.is_empty() {
        let mut block = format!("Accepted findings, {}:", accepted.len());
        for f in accepted {
            let rule = field(f, "rule").unwrap_or_else(|| "unknown".into());
            let who = match by(f).as_str() {
                "package" => "the package",
                "cluster" => "this cluster",
                _ => "an unknown source",
            };
            let reason = field(&f["accepted"], "reason").unwrap_or_default();
            block.push_str(&format!(
                "\n  {rule}: {}\n    accepted by {who}: {reason}",
                place_and_message(f)
            ));
        }
        out.push(block);
    }
    if verbose && !rules_off.is_empty() {
        let mut block = format!("Rules off, {}:", rules_off.len());
        for off in rules_off {
            block.push_str(&format!("\n  {}\n    turned off by this cluster", off.rule));
            if let Some(reason) = &off.reason {
                block.push_str(&format!(": {reason}"));
            }
        }
        out.push(block);
    }
    out.join("\n\n")
}

/// Return the line that counts accepted findings and rules that are off,
/// such as "3 findings accepted (2 by packages, 1 by this cluster), 1 rule off.",
/// or `None` when there is neither. `accepted_by` holds the `by` of each
/// accepted finding.
fn accepted_summary(accepted_by: &[String], rules_off: usize) -> Option<String> {
    let count = |by: &str| accepted_by.iter().filter(|b| b.as_str() == by).count();
    let mut sources = Vec::new();
    match count("package") {
        0 => {}
        1 => sources.push("1 by a package".to_string()),
        n => sources.push(format!("{n} by packages")),
    }
    match count("cluster") {
        0 => {}
        n => sources.push(format!("{n} by this cluster")),
    }
    let mut parts = Vec::new();
    match accepted_by.len() {
        0 => {}
        1 => parts.push(format!("1 finding accepted ({})", sources.join(", "))),
        n => parts.push(format!("{n} findings accepted ({})", sources.join(", "))),
    }
    match rules_off {
        0 => {}
        1 => parts.push("1 rule off".to_string()),
        n => parts.push(format!("{n} rules off")),
    }
    if parts.is_empty() {
        None
    } else {
        Some(format!("{}.", parts.join(", ")))
    }
}

/// Convert scorecard findings to SARIF 2.1.0 JSON.
fn to_sarif(scorecard_report: &serde_json::Value) -> serde_json::Value {
    let findings = scorecard_report
        .get("findings")
        .and_then(|f| f.as_array())
        .cloned()
        .unwrap_or_default();

    let mut rules: Vec<serde_json::Value> = Vec::new();
    let mut rule_indices: std::collections::HashMap<String, usize> =
        std::collections::HashMap::new();

    for finding in &findings {
        let rule_id = finding
            .get("rule")
            .and_then(|r| r.as_str())
            .unwrap_or("unknown");
        if !rule_indices.contains_key(rule_id) {
            let idx = rules.len();
            rule_indices.insert(rule_id.to_string(), idx);
            rules.push(serde_json::json!({
                "id": rule_id,
                "shortDescription": { "text": rule_id },
                "defaultConfiguration": {
                    "level": match finding.get("severity").and_then(|s| s.as_str()) {
                        Some("error") => "error",
                        Some("warning") => "warning",
                        _ => "note"
                    }
                },
                "properties": {
                    "tags": finding.get("tags").cloned().unwrap_or(serde_json::json!([]))
                }
            }));
        }
    }

    let results: Vec<serde_json::Value> = findings
        .iter()
        .map(|f| {
            let rule_id = f.get("rule").and_then(|r| r.as_str()).unwrap_or("unknown");
            let severity = f
                .get("severity")
                .and_then(|s| s.as_str())
                .unwrap_or("warning");
            let level = match severity {
                "error" => "error",
                "warning" => "warning",
                _ => "note",
            };
            let message = f
                .get("message")
                .and_then(|m| m.as_str())
                .unwrap_or("check failed");
            let namespace = f.get("namespace").and_then(|n| n.as_str());
            let instance = f.get("instance").and_then(|i| i.as_str());
            let resource = f.get("resource").and_then(|r| r.as_str());

            let location_text = [namespace, instance, resource]
                .iter()
                .filter_map(|s| *s)
                .collect::<Vec<_>>()
                .join("/");

            let mut result = serde_json::json!({
                "ruleId": rule_id,
                "ruleIndex": rule_indices.get(rule_id).copied().unwrap_or(0),
                "level": level,
                "message": { "text": message }
            });

            if !location_text.is_empty() {
                result["locations"] = serde_json::json!([{
                    "logicalLocations": [{
                        "fullyQualifiedName": location_text,
                        "kind": f.get("level").and_then(|l| l.as_str()).unwrap_or("module")
                    }]
                }]);
            }

            if let Some(acceptance) = f.get("accepted").filter(|a| a.is_object()) {
                // A package accepts in the definition of the object. A
                // cluster accepts in its own settings.
                let kind = match acceptance.get("by").and_then(|b| b.as_str()) {
                    Some("cluster") => "external",
                    _ => "inSource",
                };
                result["suppressions"] = serde_json::json!([{
                    "kind": kind,
                    "status": "accepted",
                    "justification": acceptance.get("reason").and_then(|r| r.as_str()).unwrap_or("")
                }]);
            }

            result
        })
        .collect();

    serde_json::json!({
        "$schema": "https://raw.githubusercontent.com/oasis-tcs/sarif-spec/main/sarif-2.1/schema/sarif-schema-2.1.0.json",
        "version": "2.1.0",
        "runs": [{
            "tool": {
                "driver": {
                    "name": "kix",
                    "informationUri": keys::WEBSITE,
                    "rules": rules
                }
            },
            "results": results
        }]
    })
}

/// Return the findings of an evaluation that failed, in the shape of a
/// scorecard report, so a failing job does not upload an empty SARIF run.
///
/// Each error the Kix library raised becomes one finding, under the name of
/// the check or scorecard rule that raised it. An evaluation that failed
/// with no such error becomes one finding of the rule `kix/eval-failure`.
fn eval_failure_sarif(failed: &CheckResult) -> serde_json::Value {
    let findings: Vec<serde_json::Value> = if failed.findings.is_empty() {
        vec![serde_json::json!({
            "rule": EVAL_FAILURE_RULE,
            "severity": "error",
            "message": failed.details,
        })]
    } else {
        failed
            .findings
            .iter()
            .map(|e| {
                let mut finding = serde_json::json!({
                    "rule": e.get("rule").and_then(|r| r.as_str()).unwrap_or(EVAL_FAILURE_RULE),
                    "severity": "error",
                    "message": e.get("message").cloned().unwrap_or_default(),
                });
                if let Some(instance) = e.get("instance") {
                    finding["instance"] = instance.clone();
                }
                finding
            })
            .collect()
    };
    serde_json::json!({ "findings": findings })
}

/// The SARIF rule of an evaluation that failed with no named check.
const EVAL_FAILURE_RULE: &str = "kix/eval-failure";

/// Return the eval row of an evaluation that passed. The Kix library's
/// warnings become its findings, because Kix does not show Nix's trace
/// output for an evaluation that passed.
fn eval_passed(output: &kix::eval::ClusterOutput) -> CheckResult {
    let mut details = format!("{} manifests evaluated", output.raw_manifests.len());
    if !output.warnings.is_empty() {
        details.push_str(&format!(", {} warnings", output.warnings.len()));
    }
    CheckResult {
        findings: output.warnings.iter().map(warning_finding).collect(),
        warnings: output.warnings.clone(),
        ..CheckResult::row("eval", "pass", details)
    }
}

/// Return a library warning as a finding: its fields and `severity`.
fn warning_finding(w: &kix::eval::library_record::LibraryRecord) -> serde_json::Value {
    let mut finding = serde_json::to_value(w).unwrap_or_default();
    finding["severity"] = "warning".into();
    finding
}

/// The rule of the SOPS file checks in findings and SARIF.
const SOPS_RULE: &str = "kix/sops-file";

/// Return the row of the SOPS file checks, which read each file without
/// decrypting it, or `None` when the build has no SOPS Secret.
fn sops_row(check: &kix::cluster::SopsCheck) -> Option<CheckResult> {
    if check.files == 0 && check.not_read == 0 && check.skipped == 0 {
        return None;
    }
    let files = match check.files {
        1 => "1 file".to_string(),
        n => format!("{n} files"),
    };
    let not_here = match check.not_read {
        0 => String::new(),
        n => format!(", {n} not on this machine"),
    };
    let not_read = match check.skipped {
        0 => String::new(),
        n => format!(", {n} skipped"),
    };
    let errors = check.findings.iter().filter(|f| f.error).count();
    let warnings = check.findings.len() - errors;
    let findings = check
        .findings
        .iter()
        .map(|f| {
            serde_json::json!({
                "rule": SOPS_RULE,
                "severity": if f.error { "error" } else { "warning" },
                "message": f.message,
                "namespace": f.secret.namespace,
                "resource": format!("Secret/{}", f.secret.name),
            })
        })
        .collect();
    Some(CheckResult {
        findings,
        not_read: Some(check.not_read),
        skipped: Some(check.skipped),
        ..CheckResult::row(
            "sops",
            if errors > 0 { "fail" } else { "pass" },
            format!("{files} checked{not_read}{not_here}, {errors} errors, {warnings} warnings"),
        )
    })
}

pub fn run(args: &CheckArgs, ctx: &mut CommandContext) -> Result<Exit> {
    let mut results: Vec<CheckResult> = Vec::new();

    let spinner = output::spinner(format!("Checking cluster '{}'...", args.cluster));

    // `buildCluster` runs constructor validators, error-severity scorecard
    // rules, and cross-resource resolution checks (`kix/lib/eval/validate.nix`)
    // as assertions, so a failure in any of them surfaces here as an eval error.
    let eval_result = ctx.evaluator()?.eval_cluster(&args.cluster);

    if let Some(sp) = &spinner {
        sp.finish_and_clear();
    }

    let cluster_output = match eval_result {
        Ok(output) => {
            results.push(eval_passed(&output));
            Some(output)
        }
        Err(kix::eval::error::KixEvalError::ClusterNotFound { name }) => {
            return Err(miette::miette!("{}", ctx.cluster_not_found(name)));
        }
        Err(e) => {
            // Errors the Kix library raised keep their fields in `-o json`.
            let findings = match &e {
                kix::eval::error::KixEvalError::Library(errors) => errors
                    .errors
                    .iter()
                    .filter_map(|e| serde_json::to_value(e).ok())
                    .collect(),
                _ => Vec::new(),
            };
            results.push(CheckResult {
                findings,
                ..CheckResult::row("eval", "fail", e.to_string())
            });
            None
        }
    };

    if let Some(output) = &cluster_output {
        results.push(match &output.scorecard_report {
            Some(report) => scorecard_row(report),
            None => CheckResult::row(
                "scorecard",
                "skip",
                "scorecard not enabled in cluster definition".into(),
            ),
        });
    }

    if let Some(output) = &cluster_output
        && let Some(row) = sops_row(&kix::cluster::check_sops_files(&output.raw_manifests))
    {
        results.push(row);
    }

    let has_failure = results.iter().any(|r| r.result == "fail");
    let at_level = findings_at(&results, args.fail_on);

    let response = CheckResponse {
        results,
        verbose: ctx.global.verbose > 0,
    };
    output::result(&response)?;
    if !has_failure && at_level > 0 {
        // No row says `fail`, so say why the exit status is 1.
        eprintln!(
            "kix check failed: {at_level} finding(s) at `{level}` or above (`--fail-on {level}`).",
            level = args.fail_on.name()
        );
    }
    Ok(Exit::failure_if(has_failure || at_level > 0))
}

/// Return the scorecard row for the report in `kix-scorecard.json`. The
/// row fails when `findings` holds one at `error`.
fn scorecard_row(report: &serde_json::Value) -> CheckResult {
    let list = |name: &str| {
        report
            .get(name)
            .and_then(|f| f.as_array())
            .cloned()
            .unwrap_or_default()
    };
    let findings = list("findings");
    let accepted = list("accepted");
    let count = |severity: &str| {
        findings
            .iter()
            .filter(|f| f.get("severity").and_then(|s| s.as_str()) == Some(severity))
            .count()
    };
    let summary = ScorecardSummary {
        errors: count("error"),
        warnings: count("warning"),
        info: count("info"),
        accepted: accepted.len(),
    };
    let rules_off = report
        .get("rulesOff")
        .and_then(|r| serde_json::from_value(r.clone()).ok())
        .unwrap_or_default();
    CheckResult {
        findings,
        accepted,
        rules_off,
        ..CheckResult::row(
            "scorecard",
            if summary.errors > 0 { "fail" } else { "pass" },
            format!(
                "{} errors, {} warnings, {} info",
                summary.errors, summary.warnings, summary.info
            ),
        )
    }
    .with_summary(summary)
}

/// Return how many of the `findings` in `results` are at `level` or above.
/// The `accepted` list is not counted, and neither are the errors of a
/// failed evaluation, whose row already fails.
fn findings_at(results: &[CheckResult], level: crate::cli::FailOn) -> usize {
    results
        .iter()
        .filter(|r| !(r.tool == "eval" && r.result == "fail"))
        .flat_map(|r| &r.findings)
        .filter(|f| {
            level.reached_by(
                f.get("severity")
                    .and_then(|s| s.as_str())
                    .unwrap_or("warning"),
            )
        })
        .count()
}

#[cfg(test)]
mod sarif_tests {
    use super::*;

    fn failed_with(details: &str, errors: Vec<serde_json::Value>) -> CheckResult {
        CheckResult {
            findings: errors,
            ..CheckResult::row("eval", "fail", details.into())
        }
    }

    /// Each error of a failed evaluation becomes a SARIF result under the
    /// rule that raised it.
    #[test]
    fn a_failed_eval_gives_a_result_for_each_error() {
        let failed = failed_with(
            "cluster 'c' has 2 problems",
            vec![
                serde_json::json!({
                    "rule": "validation.volumeHasSource",
                    "instance": "apps/web",
                    "message": "Deployment apps/web has volume 'cache' with no source",
                }),
                serde_json::json!({ "message": "meta.scope is wrong" }),
            ],
        );
        let sarif = to_sarif(&eval_failure_sarif(&failed));
        let results = sarif["runs"][0]["results"].as_array().expect("results");

        assert_eq!(results.len(), 2, "one result for each error");
        assert_eq!(results[0]["ruleId"], "validation.volumeHasSource");
        assert_eq!(results[0]["level"], "error");
        assert_eq!(
            results[0]["message"]["text"],
            "Deployment apps/web has volume 'cache' with no source"
        );
        assert_eq!(
            results[0]["locations"][0]["logicalLocations"][0]["fullyQualifiedName"],
            "apps/web"
        );
        assert_eq!(results[1]["ruleId"], "kix/eval-failure");
    }

    #[test]
    fn an_eval_failure_with_no_rule_still_reports_something() {
        let failed = failed_with("error: attribute 'foo' missing", Vec::new());
        let sarif = to_sarif(&eval_failure_sarif(&failed));
        let results = sarif["runs"][0]["results"].as_array().expect("results");

        assert_eq!(results.len(), 1);
        assert_eq!(results[0]["ruleId"], "kix/eval-failure");
        assert_eq!(results[0]["level"], "error");
    }

    fn passed_with(warnings: &[&str]) -> CheckResponse {
        let output = kix::eval::ClusterOutput {
            name: "c".into(),
            raw_manifests: vec![serde_json::json!({})],
            scorecard_report: None,
            extra_images: None,
            warnings: warnings
                .iter()
                .map(|w| kix::eval::library_record::LibraryRecord {
                    rule: Some("library.packageWarning".into()),
                    instance: Some("a/b".into()),
                    option: Some("replicas".into()),
                    message: w.to_string(),
                    ..Default::default()
                })
                .collect(),
        };
        CheckResponse {
            results: vec![eval_passed(&output)],
            verbose: false,
        }
    }

    /// The library's warnings follow the table.
    #[test]
    fn library_warnings_are_listed_under_the_table() {
        let text = passed_with(&["first", "second"]).text();
        assert!(text.contains("1 manifests evaluated, 2 warnings"), "{text}");
        assert!(
            text.contains("Warnings, 2:\n  library.packageWarning: a/b: first"),
            "{text}"
        );
        assert!(!passed_with(&[]).text().contains("Warnings"));
    }

    /// A warning's finding in JSON keeps every field of the record.
    #[test]
    fn library_warnings_keep_their_fields() {
        let response = passed_with(&["first"]);
        let finding = &response.results[0].findings[0];
        assert_eq!(finding["severity"], "warning");
        assert_eq!(finding["rule"], "library.packageWarning");
        assert_eq!(finding["instance"], "a/b");
        assert_eq!(finding["option"], "replicas");
        assert_eq!(finding["message"], "first");
    }

    /// SARIF lists every library warning under one rule, whatever its name.
    #[test]
    fn library_warnings_are_sarif_results() {
        let sarif = passed_with(&["first"]).sarif();
        let results = sarif["runs"][0]["results"].as_array().expect("results");
        assert_eq!(results.len(), 1);
        assert_eq!(results[0]["ruleId"], LIBRARY_WARNING_RULE);
        assert_eq!(results[0]["level"], "warning");
        assert_eq!(results[0]["message"]["text"], "first");
    }

    /// The SOPS row fails on an error, lists each finding under its rule,
    /// and is left out when the build has no SOPS file.
    #[test]
    fn sops_findings_get_a_row_of_their_own() {
        assert!(sops_row(&kix::cluster::SopsCheck::default()).is_none());
        let finding = |error: bool, message: &str| kix::cluster::SopsFinding {
            secret: kix::manifest::types::ResourceId::new("", "Secret", "app", "db"),
            error,
            message: message.into(),
        };
        let check = kix::cluster::SopsCheck {
            files: 2,
            not_read: 0,
            skipped: 0,
            findings: vec![finding(true, "missing"), finding(false, "extra")],
        };
        let row = sops_row(&check).expect("row");
        assert_eq!(row.result, "fail");
        assert_eq!(row.details, "2 files checked, 1 errors, 1 warnings");
        let response = CheckResponse {
            results: vec![row],
            verbose: false,
        };
        let text = response.text();
        assert!(
            text.contains("kix/sops-file (error), 1:\n  app/Secret/db: missing"),
            "{text}"
        );
        let sarif = response.sarif();
        assert_eq!(sarif["runs"][0]["results"][0]["ruleId"], SOPS_RULE);
    }

    /// The row counts the files Kix did not examine apart from those it
    /// checked, with no warning, and shows them when it checked none.
    #[test]
    fn the_sops_row_counts_files_it_did_not_examine() {
        let row = sops_row(&kix::cluster::SopsCheck {
            files: 2,
            not_read: 0,
            skipped: 1,
            findings: Vec::new(),
        })
        .expect("row");
        assert_eq!(row.result, "pass");
        assert_eq!(
            row.details,
            "2 files checked, 1 skipped, 0 errors, 0 warnings"
        );
        let json = serde_json::to_value(&row).unwrap();
        assert_eq!(json["skipped"], 1);
        let only = sops_row(&kix::cluster::SopsCheck {
            files: 0,
            not_read: 0,
            skipped: 1,
            findings: Vec::new(),
        })
        .expect("row");
        assert_eq!(
            only.details,
            "0 files checked, 1 skipped, 0 errors, 0 warnings"
        );
    }

    /// The row says how many files are not on this machine, and is shown
    /// when none of them is.
    #[test]
    fn the_sops_row_counts_files_that_are_not_here() {
        let row = |files, not_read| {
            sops_row(&kix::cluster::SopsCheck {
                files,
                not_read,
                skipped: 0,
                findings: Vec::new(),
            })
            .expect("row")
        };
        let some = row(3, 2);
        assert_eq!(some.result, "pass");
        assert_eq!(
            some.details,
            "3 files checked, 2 not on this machine, 0 errors, 0 warnings"
        );
        let json = serde_json::to_value(&some).unwrap();
        assert_eq!(json["not_read"], 2);
        let none = row(0, 4);
        assert_eq!(
            none.details,
            "0 files checked, 4 not on this machine, 0 errors, 0 warnings"
        );
    }

    /// A report with one warning, one finding a package accepts, one the
    /// cluster accepts, one unused acceptance, and one rule off.
    fn report_with_acceptances() -> serde_json::Value {
        serde_json::json!({
            "findings": [
                {
                    "rule": "reliability.hasMemoryLimit", "severity": "warning",
                    "level": "manifest", "namespace": "apps", "instance": "web",
                    "kind": "Deployment", "resource": "web", "container": "web",
                    "message": "container 'web' has no memory limit, so it can exhaust the node's memory. Set resources.limits.memory."
                },
                {
                    "rule": "scorecard.unusedAcceptance", "severity": "warning",
                    "level": "manifest", "namespace": "apps", "instance": "web",
                    "kind": "Deployment", "resource": "web", "container": null,
                    "message": "Deployment 'web' accepts security.noLatestTag, but that rule reported no matching finding. Remove the unused `accept` entry."
                }
            ],
            "accepted": [
                {
                    "rule": "reliability.hasLivenessProbe", "severity": "warning",
                    "level": "manifest", "namespace": "apps", "instance": "web",
                    "kind": "Deployment", "resource": "web", "container": "web",
                    "message": "container 'web' has no livenessProbe",
                    "accepted": { "by": "package", "reason": "web v1 serves no health endpoint." }
                },
                {
                    "rule": "security.nonRoot", "severity": "error",
                    "level": "manifest", "namespace": "kube-system", "instance": "agent",
                    "kind": "DaemonSet", "resource": "agent", "container": "agent",
                    "message": "container 'agent' may run as root",
                    "accepted": { "by": "cluster", "reason": "The agent reads files that any user on the node may own." }
                }
            ],
            "rulesOff": [ { "rule": "governance.hasOwner", "reason": null } ]
        })
    }

    fn scorecard_response(verbose: bool) -> CheckResponse {
        CheckResponse {
            results: vec![scorecard_row(&report_with_acceptances())],
            verbose,
        }
    }

    /// An accepted finding is counted apart, so an accepted `error` does not
    /// fail the row, and JSON carries the counts and the rules that are off.
    #[test]
    fn the_scorecard_row_counts_accepted_findings_apart() {
        let row = scorecard_row(&report_with_acceptances());
        assert_eq!(row.result, "pass");
        assert_eq!(row.details, "0 errors, 2 warnings, 0 info");
        let json = serde_json::to_value(&row).unwrap();
        assert_eq!(
            json["summary"],
            serde_json::json!({ "errors": 0, "warnings": 2, "info": 0, "accepted": 2 })
        );
        assert_eq!(
            json["rules_off"],
            serde_json::json!([{ "rule": "governance.hasOwner" }])
        );
        let findings = json["findings"].as_array().unwrap();
        assert_eq!(findings.len(), 2);
        assert!(findings.iter().all(|f| f.get("accepted").is_none()));
        assert_eq!(json["accepted"].as_array().unwrap().len(), 2);
        assert_eq!(json["accepted"][0]["accepted"]["by"], "package");
    }

    /// Without `-v`, one line counts the accepted findings and the rules
    /// that are off, and none of them is listed.
    #[test]
    fn accepted_findings_are_one_line_by_default() {
        let text = scorecard_response(false).text();
        assert!(
            text.ends_with(
                "2 findings accepted (1 by a package, 1 by this cluster), 1 rule off. \
                 Run with -v to list them."
            ),
            "{text}"
        );
        assert!(!text.contains("has no livenessProbe"), "{text}");
        assert!(!text.contains("may run as root"), "{text}");
        assert!(
            text.contains(
                "scorecard.unusedAcceptance (warning), 1:\n  apps/web/web: Deployment 'web' \
                 accepts security.noLatestTag, but that rule reported no matching finding. Remove the unused `accept` entry."
            ),
            "{text}"
        );
    }

    /// With `-v`, each accepted finding is listed with who accepted it and
    /// why, and each rule that is off is listed.
    #[test]
    fn verbose_lists_accepted_findings_and_rules_off() {
        let text = scorecard_response(true).text();
        assert!(
            text.contains(
                "2 findings accepted (1 by a package, 1 by this cluster), 1 rule off.\n\n"
            ),
            "{text}"
        );
        assert!(
            text.contains(
                "Accepted findings, 2:\n  reliability.hasLivenessProbe: apps/web/web: container 'web' \
                 has no livenessProbe\n    accepted by the package: web v1 serves no health \
                 endpoint.\n  security.nonRoot: kube-system/agent/agent: container 'agent' may \
                 run as root\n    accepted by this cluster: The agent reads files"
            ),
            "{text}"
        );
        assert!(
            text.ends_with("Rules off, 1:\n  governance.hasOwner\n    turned off by this cluster"),
            "{text}"
        );
    }

    /// A finding that the cluster's `scorecard.exceptions` accepts is counted
    /// and listed as accepted by this cluster, and a rule that is off is
    /// listed with the reason its setting gives.
    #[test]
    fn cluster_acceptances_and_reasons_are_listed() {
        let report = serde_json::json!({
            "findings": [],
            "accepted": [{
                "rule": "security.readOnlyRootfs", "severity": "warning",
                "defaultSeverity": "warning", "level": "manifest",
                "namespace": "ingress", "instance": "ingress-nginx", "kind": "Deployment",
                "resource": "ingress-nginx-controller", "container": "controller",
                "message": "container 'controller' does not set readOnlyRootFilesystem",
                "accepted": { "by": "cluster", "reason": "The controller writes nginx.conf." }
            }],
            "rulesOff": [
                { "rule": "governance.hasOwner", "reason": "One team runs this cluster." }
            ]
        });
        let row = scorecard_row(&report);
        let json = serde_json::to_value(&row).unwrap();
        assert_eq!(
            json["rules_off"],
            serde_json::json!([
                { "rule": "governance.hasOwner", "reason": "One team runs this cluster." }
            ])
        );
        let text = |verbose| {
            CheckResponse {
                results: vec![scorecard_row(&report)],
                verbose,
            }
            .text()
        };
        assert!(
            text(false).ends_with(
                "1 finding accepted (1 by this cluster), 1 rule off. Run with -v to list them."
            ),
            "{}",
            text(false)
        );
        let listed = text(true);
        assert!(
            listed.contains("    accepted by this cluster: The controller writes nginx.conf."),
            "{listed}"
        );
        assert!(
            listed.ends_with(
                "Rules off, 1:\n  governance.hasOwner\n    turned off by this cluster: One team \
                 runs this cluster."
            ),
            "{listed}"
        );
        // SARIF marks an acceptance in the cluster definition as external.
        let sarif = CheckResponse {
            results: vec![scorecard_row(&report)],
            verbose: true,
        }
        .sarif();
        assert_eq!(
            sarif["runs"][0]["results"][0]["suppressions"][0]["kind"],
            "external"
        );
    }

    /// The line names only what there is, and is left out when there is
    /// nothing to count.
    #[test]
    fn the_accepted_line_names_only_what_there_is() {
        let by = |names: &[&str]| names.iter().map(|n| n.to_string()).collect::<Vec<_>>();
        assert_eq!(accepted_summary(&[], 0), None);
        assert_eq!(accepted_summary(&[], 2).as_deref(), Some("2 rules off."));
        assert_eq!(
            accepted_summary(&by(&["package", "package", "cluster"]), 0).as_deref(),
            Some("3 findings accepted (2 by packages, 1 by this cluster).")
        );
    }

    /// SARIF leaves accepted findings out by default. With `-v` it holds
    /// them with a suppression that gives the reason.
    #[test]
    fn sarif_suppresses_accepted_findings() {
        let default = scorecard_response(false).sarif();
        let results = default["runs"][0]["results"].as_array().expect("results");
        assert_eq!(results.len(), 2);
        assert!(results.iter().all(|r| r.get("suppressions").is_none()));

        let verbose = scorecard_response(true).sarif();
        let results = verbose["runs"][0]["results"].as_array().expect("results");
        assert_eq!(results.len(), 4);
        assert_eq!(results[2]["ruleId"], "reliability.hasLivenessProbe");
        assert_eq!(
            results[2]["suppressions"],
            serde_json::json!([{
                "kind": "inSource",
                "status": "accepted",
                "justification": "web v1 serves no health endpoint."
            }])
        );
        assert_eq!(results[3]["suppressions"][0]["kind"], "external");
        assert!(results[0].get("suppressions").is_none());
        assert!(results[1].get("suppressions").is_none());
    }

    /// `--fail-on` counts the findings at its level or above, and never an
    /// accepted one.
    #[test]
    fn fail_on_counts_findings_at_or_above_its_level() {
        use crate::cli::FailOn;
        let results = vec![scorecard_row(&report_with_acceptances())];
        // The accepted `error` finding does not count at any level.
        assert_eq!(findings_at(&results, FailOn::Error), 0);
        assert_eq!(findings_at(&results, FailOn::Warning), 2);
        assert_eq!(findings_at(&results, FailOn::Info), 2);

        let info_only = vec![scorecard_row(&serde_json::json!({
            "findings": [{ "rule": "governance.hasDescription", "severity": "info", "message": "m" }]
        }))];
        assert_eq!(findings_at(&info_only, FailOn::Warning), 0);
        assert_eq!(findings_at(&info_only, FailOn::Info), 1);

        // A library warning on the eval row counts as a warning.
        let warned = passed_with(&["first"]);
        assert_eq!(findings_at(&warned.results, FailOn::Warning), 1);
        assert_eq!(findings_at(&warned.results, FailOn::Error), 0);
    }

    /// Verify that a successful evaluation with the scorecard disabled emits an
    /// empty SARIF run.
    #[test]
    fn no_scorecard_data_is_an_empty_run() {
        let sarif = to_sarif(&serde_json::json!({"findings": []}));
        assert!(
            sarif["runs"][0]["results"]
                .as_array()
                .expect("results")
                .is_empty()
        );
    }
}
