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
    /// checks' findings on the sops row. On the eval row, the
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
    /// On the sops row, how many SOPS files the build names that are not on
    /// this machine, so Kix did not check them. Absent on other rows.
    #[serde(skip_serializing_if = "Option::is_none")]
    not_read: Option<usize>,
    /// On the sops row, how many SOPS files Kix found but did not examine:
    /// a format other than YAML or JSON, a file it could not parse, or one
    /// with no `sops` block. Absent on other rows.
    #[serde(skip_serializing_if = "Option::is_none")]
    skipped: Option<usize>,
    /// The library's warnings on the eval row, for the text output.
    #[serde(skip)]
    #[schemars(skip)]
    warnings: Vec<kix::eval::library_record::LibraryRecord>,
}

/// The rows of `kix check`. JSON and YAML print the bare list.
#[derive(serde::Serialize, schemars::JsonSchema)]
#[serde(transparent)]
pub(crate) struct CheckResponse {
    results: Vec<CheckResult>,
    /// Whether to list `info` findings too.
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
                _ => list_findings(&r.findings, self.verbose),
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
    /// Return the findings as SARIF. A failed evaluation becomes one finding,
    /// attributed to the scorecard rule when the message names one.
    fn sarif(&self) -> serde_json::Value {
        if let Some(failed) = self
            .results
            .iter()
            .find(|r| r.tool == "eval" && r.result == "fail")
        {
            return to_sarif(&eval_failure_sarif(&failed.details));
        }
        let mut findings = Vec::new();
        for r in &self.results {
            for finding in &r.findings {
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
/// `info` findings are listed only when `verbose`.
fn list_findings(findings: &[serde_json::Value], verbose: bool) -> String {
    let field =
        |f: &serde_json::Value, k: &str| f.get(k).and_then(|v| v.as_str()).map(str::to_string);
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
        let place = ["namespace", "instance", "resource"]
            .iter()
            .filter_map(|k| field(f, k))
            .collect::<Vec<_>>()
            .join("/");
        let message = field(f, "message").unwrap_or_default();
        let line = if place.is_empty() {
            message
        } else {
            format!("{place}: {message}")
        };
        let rule = field(f, "rule").unwrap_or_else(|| "unknown".into());
        groups
            .entry((rank, format!("{rule} ({severity})")))
            .or_default()
            .push(line);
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
    out.join("\n\n")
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

/// Build a synthetic scorecard report for an evaluation that failed before
/// producing a scorecard.
///
/// An error-severity scorecard finding becomes a failed assertion in
/// `scorecardToWarnings`, which stops evaluation before a report is produced.
/// Emit the evaluation failure as a finding so a failing job does not upload an
/// empty SARIF run.
///
/// Nix stops at the first failed assertion, so each run can report at most one
/// scorecard error. The message format `[scorecard:<rule>] <loc>: <text>`
/// identifies the responsible rule.
fn eval_failure_sarif(message: &str) -> serde_json::Value {
    let parsed = message
        .split_once("[scorecard:")
        .and_then(|(_, rest)| rest.split_once(']'))
        .map(|(rule, rest)| (rule.trim().to_string(), rest.trim_start().to_string()));

    let (rule_id, text) = match parsed {
        Some((rule, rest)) => (format!("scorecard/{rule}"), rest),
        None => ("kix/eval-failure".to_string(), message.to_string()),
    };

    serde_json::json!({
        "findings": [{
            "rule": rule_id,
            "severity": "error",
            "message": text,
        }]
    })
}

/// Return the eval row of an evaluation that passed. The Kix library's
/// warnings become its findings, because Kix does not show Nix's trace
/// output for an evaluation that passed.
fn eval_passed(output: &kix::eval::ClusterOutput) -> CheckResult {
    let mut details = format!("{} manifests evaluated", output.raw_manifests.len());
    if !output.warnings.is_empty() {
        details.push_str(&format!(", {} warnings", output.warnings.len()));
    }
    CheckResult {
        tool: "eval".into(),
        result: "pass".into(),
        details,
        findings: output.warnings.iter().map(warning_finding).collect(),
        warnings: output.warnings.clone(),
        not_read: None,
        skipped: None,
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
        tool: "sops".into(),
        result: if errors > 0 { "fail" } else { "pass" }.into(),
        details: format!(
            "{files} checked{not_read}{not_here}, {errors} errors, {warnings} warnings"
        ),
        findings,
        warnings: Vec::new(),
        not_read: Some(check.not_read),
        skipped: Some(check.skipped),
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
                tool: "eval".into(),
                result: "fail".into(),
                details: e.to_string(),
                findings,
                warnings: Vec::new(),
                not_read: None,
                skipped: None,
            });
            None
        }
    };

    if let Some(output) = &cluster_output {
        if let Some(report) = &output.scorecard_report {
            if let Some(findings) = report.get("findings").and_then(|f| f.as_array()) {
                let errors = findings
                    .iter()
                    .filter(|f| f.get("severity").and_then(|s| s.as_str()) == Some("error"))
                    .count();
                let warnings = findings
                    .iter()
                    .filter(|f| f.get("severity").and_then(|s| s.as_str()) == Some("warning"))
                    .count();
                let infos = findings
                    .iter()
                    .filter(|f| f.get("severity").and_then(|s| s.as_str()) == Some("info"))
                    .count();

                let result_str = if errors > 0 { "fail" } else { "pass" };
                results.push(CheckResult {
                    tool: "scorecard".into(),
                    result: result_str.into(),
                    details: format!("{} errors, {} warnings, {} info", errors, warnings, infos),
                    findings: findings.clone(),
                    warnings: Vec::new(),
                    not_read: None,
                    skipped: None,
                });
            }
        } else {
            results.push(CheckResult {
                tool: "scorecard".into(),
                result: "skip".into(),
                details: "scorecard not enabled in cluster definition".into(),
                findings: Vec::new(),
                warnings: Vec::new(),
                not_read: None,
                skipped: None,
            });
        }
    }

    if let Some(output) = &cluster_output
        && let Some(row) = sops_row(&kix::cluster::check_sops_files(&output.raw_manifests))
    {
        results.push(row);
    }

    let has_failure = results.iter().any(|r| r.result == "fail");

    let response = CheckResponse {
        results,
        verbose: ctx.global.verbose > 0,
    };
    output::result(&response)?;
    Ok(Exit::failure_if(has_failure))
}

#[cfg(test)]
mod sarif_tests {
    use super::*;

    /// Verify that an evaluation failure from an error-severity rule produces a
    /// SARIF finding attributed to that rule.
    #[test]
    fn a_failed_eval_becomes_a_finding_attributed_to_its_rule() {
        let msg = "[scorecard:reliability.volumeHasSource] apps/web/Deployment-web: \
                   volume 'cache' has no source";
        let sarif = to_sarif(&eval_failure_sarif(msg));
        let results = sarif["runs"][0]["results"].as_array().expect("results");

        assert_eq!(results.len(), 1, "an eval failure must produce one result");
        assert_eq!(
            results[0]["ruleId"],
            "scorecard/reliability.volumeHasSource"
        );
        assert_eq!(results[0]["level"], "error");
        assert_eq!(
            results[0]["message"]["text"],
            "apps/web/Deployment-web: volume 'cache' has no source"
        );
    }

    #[test]
    fn an_eval_failure_with_no_rule_still_reports_something() {
        let sarif = to_sarif(&eval_failure_sarif("error: attribute 'foo' missing"));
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
            text.contains(
                "Warnings from the Kix library, 2:\n  library.packageWarning: a/b: first"
            ),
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
