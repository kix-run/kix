//! Write a compliance audit bundle to disk.
//!
//! Produces the following tree:
//!
//! ```text
//! compliance/
//!   scorecard-results.sarif     # SARIF 2.1.0 from the scorecard
//!   sbom.json                   # CycloneDX 1.6
//!   provenance.json             # SLSA v1 in-toto Statement
//!   assessment-results.json     # OSCAL Assessment Results
//!   audit-report.md             # human-readable summary
//! ```
//!
//! The OSCAL assessment maps scorecard findings to framework controls via a
//! static mapping table in `framework_mapping`. Other
//! frameworks reuse the same mechanism.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use miette::{IntoDiagnostic, Result, WrapErr, miette};
use serde::Deserialize;
use serde_json::{Value, json};

use kix::eval::store_graph::StoreGraph;

use crate::cli::{ComplianceAuditArgs, ComplianceFramework};
use crate::output;

use super::{attest, sbom, shared};
use crate::commands::CommandContext;
use kix::manifest::keys;

pub fn run(args: &ComplianceAuditArgs, ctx: &mut CommandContext) -> Result<()> {
    let out_dir = PathBuf::from(&args.out);
    if out_dir.exists() && !args.force {
        return Err(miette!(
            "output directory '{}' already exists; pass --force to overwrite",
            args.out
        ));
    }

    // Build once, reuse StoreGraph + the cluster output for scorecard data.
    let graph = shared::build_and_load(ctx, &args.cluster)?;

    // The scorecard findings come from the KixEvaluator (ClusterOutput),
    // not the StoreGraph, so we run a cached eval in addition to the build.
    // The build has printed the library's warnings already.
    let cluster_output = ctx
        .evaluator()?
        .eval_cluster(&args.cluster)
        .into_diagnostic()?;
    // `None` when the cluster turned the scorecard off, or when Kix could not
    // read the report, which it has logged.
    let scorecard = cluster_output
        .scorecard_report
        .as_ref()
        .map(Scorecard::deserialize)
        .transpose()
        .into_diagnostic()
        .wrap_err("the scorecard report of the build has another form than this Kix reads")?;
    let scorecard = scorecard.as_ref();
    let findings = scorecard.map_or(&[][..], |s| &s.findings);

    fs::create_dir_all(&out_dir).into_diagnostic()?;

    let sarif = build_sarif(findings);
    write_json(&out_dir.join("scorecard-results.sarif"), &sarif)?;

    let sbom = sbom::build_sbom(&graph, &ctx.global.flake);
    write_json(&out_dir.join("sbom.json"), &sbom)?;

    let provenance =
        attest::build_attestation(&graph, &ctx.global.flake, args.builder_id.as_deref(), None);
    write_json(&out_dir.join("provenance.json"), &provenance)?;

    let oscal = build_oscal(&graph, scorecard, args.framework);
    write_json(&out_dir.join("assessment-results.json"), &oscal)?;

    let md = build_markdown_summary(&graph, scorecard, args.framework);
    fs::write(out_dir.join("audit-report.md"), md).into_diagnostic()?;

    crate::esay!();
    crate::esay!(
        "  {} audit bundle to {}",
        output::green("Wrote"),
        out_dir.display()
    );
    crate::esay!("    scorecard: {}", scorecard_summary(scorecard));
    crate::esay!("    framework: {}", framework_label(args.framework));

    Ok(())
}

fn write_json(path: &Path, value: &Value) -> Result<()> {
    let s = serde_json::to_string_pretty(value).into_diagnostic()?;
    fs::write(path, s).into_diagnostic()
}

/// The parts of `kix-scorecard.json` that the audit reads.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Scorecard {
    findings: Vec<Value>,
    accepted: Vec<Value>,
    /// Names of the rules that ran.
    rules: Vec<String>,
    rules_off: Vec<RuleOff>,
}

#[derive(Deserialize)]
struct RuleOff {
    rule: String,
}

fn text<'a>(finding: &'a Value, field: &str) -> &'a str {
    finding.get(field).and_then(Value::as_str).unwrap_or("")
}

/// Return true for a finding that someone must fix or accept.
fn is_open(finding: &Value) -> bool {
    matches!(text(finding, "severity"), "error" | "warning")
}

/// Return one line for each group of findings that match `wanted` and that
/// the cluster or a package accepted, or that the cluster lowered to `info`.
/// Findings of one rule with one reason share a line. A finding marked `detail`
/// is `info` by itself, so nobody lowered it.
fn exceptions(scorecard: &Scorecard, wanted: impl Fn(&str) -> bool) -> Vec<String> {
    let mut groups: BTreeMap<(String, String), usize> = BTreeMap::new();
    let lowered = scorecard.findings.iter().filter(|f| {
        text(f, "severity") == "info"
            && matches!(text(f, "defaultSeverity"), "error" | "warning")
            && f["detail"] != true
    });
    let accepted = scorecard.accepted.iter().map(|f| {
        let by = &f["accepted"];
        // A reason can span lines, and a line break would end the list item.
        let mut why = text(by, "reason")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        if why.is_empty() {
            why = "no reason given".into();
        }
        (f, format!("accepted by the {}: {why}", text(by, "by")))
    });
    for (f, how) in accepted.chain(lowered.map(|f| {
        let how = format!("lowered from {} to info", text(f, "defaultSeverity"));
        (f, how)
    })) {
        let rule = text(f, "rule");
        if wanted(rule) {
            *groups.entry((rule.to_string(), how)).or_default() += 1;
        }
    }
    groups
        .into_iter()
        .map(|((rule, how), n)| {
            let s = if n == 1 { "" } else { "s" };
            format!("`{rule}`, {n} finding{s} {how}")
        })
        .collect()
}

fn count_findings(findings: &[Value]) -> (usize, usize, usize) {
    let mut errors = 0;
    let mut warnings = 0;
    let mut infos = 0;
    for f in findings {
        match f.get("severity").and_then(|s| s.as_str()) {
            Some("error") => errors += 1,
            Some("warning") => warnings += 1,
            _ => infos += 1,
        }
    }
    (errors, warnings, infos)
}

/// Return what the scorecard found in words, or that there is no report.
fn scorecard_summary(scorecard: Option<&Scorecard>) -> String {
    let Some(s) = scorecard else {
        return "no scorecard report".into();
    };
    let (errors, warnings, infos) = count_findings(&s.findings);
    let mut summary = format!(
        "{errors} errors, {warnings} warnings, {infos} info, {} accepted",
        s.accepted.len()
    );
    if !s.rules_off.is_empty() {
        let off: Vec<&str> = s.rules_off.iter().map(|r| r.rule.as_str()).collect();
        summary.push_str(&format!("; rules turned off: {}", off.join(", ")));
    }
    summary
}

fn build_sarif(findings: &[Value]) -> Value {
    // Match the SARIF structure printed by `kix check -o sarif` so the audit
    // bundle is compatible with GitHub Code Scanning.
    let mut rules: Vec<Value> = Vec::new();
    let mut rule_indices: BTreeMap<String, usize> = BTreeMap::new();

    for f in findings {
        let rule_id = f.get("rule").and_then(|r| r.as_str()).unwrap_or("unknown");
        if !rule_indices.contains_key(rule_id) {
            let idx = rules.len();
            rule_indices.insert(rule_id.to_string(), idx);
            let level = match f.get("severity").and_then(|s| s.as_str()) {
                Some("error") => "error",
                Some("warning") => "warning",
                _ => "note",
            };
            rules.push(json!({
                "id": rule_id,
                "shortDescription": { "text": rule_id },
                "defaultConfiguration": { "level": level },
                "properties": {
                    "tags": f.get("tags").cloned().unwrap_or(json!([])),
                }
            }));
        }
    }

    let results: Vec<Value> = findings
        .iter()
        .map(|f| {
            let rule_id = f.get("rule").and_then(|r| r.as_str()).unwrap_or("unknown");
            let level = match f.get("severity").and_then(|s| s.as_str()) {
                Some("error") => "error",
                Some("warning") => "warning",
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

            let mut result = json!({
                "ruleId": rule_id,
                "ruleIndex": rule_indices.get(rule_id).copied().unwrap_or(0),
                "level": level,
                "message": { "text": message },
            });
            if !location_text.is_empty() {
                result["locations"] = json!([{
                    "logicalLocations": [{
                        "fullyQualifiedName": location_text,
                        "kind": f.get("level").and_then(|l| l.as_str()).unwrap_or("module"),
                    }]
                }]);
            }
            result
        })
        .collect();

    json!({
        "$schema": "https://raw.githubusercontent.com/oasis-tcs/sarif-spec/main/sarif-2.1/schema/sarif-schema-2.1.0.json",
        "version": "2.1.0",
        "runs": [{
            "tool": {
                "driver": {
                    "name": "kix",
                    "version": kix::version::running().to_string(),
                    "informationUri": keys::WEBSITE,
                    "rules": rules,
                }
            },
            "results": results,
        }]
    })
}

fn build_oscal(
    graph: &StoreGraph,
    scorecard: Option<&Scorecard>,
    framework: ComplianceFramework,
) -> Value {
    let activation_hash = shared::activation_identity_hash(graph);
    let findings = scorecard.map_or(0, |s| s.findings.len());

    // OSCAL knows only `satisfied` and `not-satisfied`, so a control that Kix
    // does not check has no finding. `remarks` names it, with what Kix has
    // for it.
    let mut findings_json: Vec<Value> = Vec::new();
    let mut checked: Vec<Value> = Vec::new();
    let mut not_checked: Vec<String> = Vec::new();
    for c in framework_controls(framework) {
        let status = c.status(scorecard);
        if status == Status::NotChecked {
            not_checked.push(format!(
                "{} ({}): {}",
                c.id.to_uppercase(),
                c.title,
                c.narrative
            ));
            continue;
        }
        checked.push(json!({ "control-id": c.id }));
        let mut target = json!({ "state": status.oscal_state() });
        let excepted = scorecard.map_or_else(Vec::new, |s| exceptions(s, |r| c.has_rule(r)));
        if !excepted.is_empty() {
            target["remarks"] = json!(format!("Exceptions: {}", excepted.join("; ")));
        }
        findings_json.push(json!({
            "uuid": shared::new_uuid(),
            "title": format!("{}: {}", c.id.to_uppercase(), c.title),
            "description": format!(
                "{} (cluster {} activation {}). Scorecard: {}.",
                c.narrative, graph.cluster_name, activation_hash, scorecard_summary(scorecard)
            ),
            "target": {
                "type": "objective-id",
                "target-id": c.id,
                "status": target,
            }
        }));
    }

    let observations = vec![
        json!({
            "uuid": shared::new_uuid(),
            "description": format!("SARIF report with {findings} findings"),
            "methods": ["TEST"],
            "relevant-evidence": [{
                "href": "./scorecard-results.sarif",
                "description": "Full scorecard findings in SARIF 2.1.0 format",
            }]
        }),
        json!({
            "uuid": shared::new_uuid(),
            "description": format!("CycloneDX SBOM with {} packages", graph.packages.len()),
            "methods": ["EXAMINE"],
            "relevant-evidence": [{
                "href": "./sbom.json",
                "description": "Software Bill of Materials (CycloneDX 1.6)",
            }]
        }),
        json!({
            "uuid": shared::new_uuid(),
            "description": "SLSA v1 provenance attestation",
            "methods": ["EXAMINE"],
            "relevant-evidence": [{
                "href": "./provenance.json",
                "description": "in-toto Statement with SLSA v1 predicate",
            }]
        }),
    ];

    let mut result = json!({
        "uuid": shared::new_uuid(),
        "title": "Build-time assessment",
        "description": format!(
            "Kix scorecard at build time for activation {}: {}",
            activation_hash, scorecard_summary(scorecard)
        ),
        "start": shared::now_rfc3339(),
        "end": shared::now_rfc3339(),
        "reviewed-controls": { "control-selections": [{}] },
        "observations": observations,
    });
    // OSCAL does not allow empty lists.
    if !checked.is_empty() {
        result["reviewed-controls"]["control-selections"][0]["include-controls"] = json!(checked);
        result["findings"] = json!(findings_json);
    }
    if !not_checked.is_empty() {
        result["remarks"] = json!(format!("Not checked by Kix. {}", not_checked.join(" ")));
    }

    json!({
        "assessment-results": {
            "uuid": shared::new_uuid(),
            "metadata": {
                "title": format!(
                    "kix compliance assessment — cluster {} ({} framework)",
                    graph.cluster_name,
                    framework_label(framework),
                ),
                "last-modified": shared::now_rfc3339(),
                "version": kix::version::running().to_string(),
                "oscal-version": "1.1.2",
            },
            "import-ap": { "href": "./component-definition.json" },
            "results": [result],
        }
    })
}

/// One control entry in a framework mapping table.
struct Control {
    id: &'static str,
    title: &'static str,
    narrative: &'static str,
    /// Beginnings of scorecard rule names. An open finding of one of these
    /// rules marks the control as not satisfied. Kix does not check a control
    /// without any.
    required_rules: &'static [&'static str],
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Status {
    Satisfied,
    /// Nothing is open, and some findings are accepted or lowered.
    SatisfiedWithExceptions,
    NotSatisfied,
    NotChecked,
}

impl Status {
    fn label(self) -> &'static str {
        match self {
            Status::Satisfied => "satisfied",
            Status::SatisfiedWithExceptions => "satisfied, with exceptions",
            Status::NotSatisfied => "not-satisfied",
            Status::NotChecked => "not checked by Kix",
        }
    }

    /// Return the OSCAL state of a control that Kix checked. OSCAL has no
    /// state for exceptions, so its `remarks` name them.
    fn oscal_state(self) -> &'static str {
        match self {
            Status::SatisfiedWithExceptions => Status::Satisfied.label(),
            other => other.label(),
        }
    }
}

impl Control {
    /// Return true when `rule` is one of the rules of this control.
    fn has_rule(&self, rule: &str) -> bool {
        self.required_rules.iter().any(|p| rule.starts_with(p))
    }

    /// Return what the scorecard says about this control. A control is
    /// checked when all rules of it ran and none of them is off. `scorecard` is
    /// `None` when the build has no scorecard report.
    fn status(&self, scorecard: Option<&Scorecard>) -> Status {
        let Some(s) = scorecard else {
            return Status::NotChecked;
        };
        let open = |f: &&Value| is_open(f) && self.has_rule(text(f, "rule"));
        let ran = |p: &&str| s.rules.iter().any(|r| r.starts_with(p));
        if s.findings.iter().any(|f| open(&f)) {
            Status::NotSatisfied
        } else if !self.required_rules.is_empty()
            && self.required_rules.iter().all(ran)
            && !s.rules_off.iter().any(|r| self.has_rule(&r.rule))
        {
            if exceptions(s, |r| self.has_rule(r)).is_empty() {
                Status::Satisfied
            } else {
                Status::SatisfiedWithExceptions
            }
        } else {
            Status::NotChecked
        }
    }
}

fn framework_label(f: ComplianceFramework) -> &'static str {
    match f {
        ComplianceFramework::Soc2 => "SOC 2",
        ComplianceFramework::Iso27001 => "ISO 27001:2022",
        ComplianceFramework::Dora => "DORA (EU Digital Operational Resilience Act)",
        ComplianceFramework::Nis2 => "NIS2 (EU Network and Information Security Directive)",
    }
}

/// Return the static control-to-rule mapping table for `f`.
fn framework_controls(f: ComplianceFramework) -> &'static [Control] {
    match f {
        ComplianceFramework::Soc2 => SOC2,
        ComplianceFramework::Iso27001 => ISO27001,
        ComplianceFramework::Dora => DORA,
        ComplianceFramework::Nis2 => NIS2,
    }
}

/// Rules that limit which pods can reach each other.
const NETWORK_RULES: &[&str] = &[
    "security.hasNetworkPolicy",
    "security.noWidenedNetworkPolicy",
];

/// Rules on what can run or change in a container.
const CONTAINER_RULES: &[&str] = &[
    "security.nonRoot",
    "security.readOnlyRootfs",
    "security.noLatestTag",
    "security.hasImageDigest",
];

/// The Trust Services Criteria have numbers and no titles, so these titles are
/// ours.
static SOC2: &[Control] = &[
    Control {
        id: "cc6.1",
        title: "Logical Access to Information Assets",
        narrative: "The scorecard checks that every namespace with a Deployment, StatefulSet, or DaemonSet has a network policy. It warns when Kix wrote a policy wider than the package asks for and a cluster setting can narrow it. Kix does not check the access of people.",
        required_rules: NETWORK_RULES,
    },
    Control {
        id: "cc6.8",
        title: "Unauthorized or Malicious Software",
        narrative: "The scorecard checks that containers do not run as root, that their root file system is read-only, and that their images name a tag other than `latest`. It reports a missing image digest at `info`, which does not fail this control. Kix does not scan for malware.",
        required_rules: CONTAINER_RULES,
    },
    Control {
        id: "cc7.1",
        title: "Detection of Configuration Changes and Vulnerabilities",
        narrative: "`kix status --check drift` compares each live object with what Kix applied, and names the fields that changed. The SBOM lists every container image, for a vulnerability scanner to read. Kix scans nothing itself.",
        required_rules: &[],
    },
    Control {
        id: "cc7.2",
        title: "Monitoring for Anomalies",
        narrative: "The build holds the monitors and alerts of the packages that ship them. No rule requires them.",
        required_rules: &[],
    },
    Control {
        id: "cc8.1",
        title: "Change Management",
        narrative: "Kix identifies each build by a hash of its content, and `provenance.json` names the builder. Kix does not check who approved or tested a change.",
        required_rules: &[],
    },
];

static ISO27001: &[Control] = &[
    Control {
        id: "a.5.9",
        title: "Inventory of information and other associated assets",
        narrative: "`sbom.json` lists the packages, the container images in their manifests, and the Nix flake inputs. Kix knows no other assets.",
        required_rules: &[],
    },
    Control {
        id: "a.8.8",
        title: "Management of technical vulnerabilities",
        narrative: "The SBOM lists every container image, for a vulnerability scanner to read. Kix scans nothing itself.",
        required_rules: &[],
    },
    Control {
        id: "a.8.9",
        title: "Configuration management",
        narrative: "The cluster definition is the baseline, and a hash identifies each build of it. The scorecard's security rules check the configuration of every workload.",
        required_rules: &["security."],
    },
    Control {
        id: "a.8.22",
        title: "Segregation of networks",
        narrative: "The scorecard checks that every namespace with a Deployment, StatefulSet, or DaemonSet has a network policy. It warns when Kix wrote a policy wider than the package asks for and a cluster setting can narrow it.",
        required_rules: NETWORK_RULES,
    },
    Control {
        id: "a.8.32",
        title: "Change management",
        narrative: "Kix identifies each build by a hash of its content, and `provenance.json` names the builder. Kix does not check who approved or tested a change.",
        required_rules: &[],
    },
];

static DORA: &[Control] = &[
    Control {
        id: "art.9",
        title: "Protection and prevention",
        narrative: "The scorecard's security rules check the configuration of every workload and the network policies.",
        required_rules: &["security."],
    },
    Control {
        id: "art.9.4.c",
        title: "Limits on access to information and ICT assets",
        narrative: "The scorecard checks that every namespace with a Deployment, StatefulSet, or DaemonSet has a network policy. It warns when Kix wrote a policy wider than the package asks for and a cluster setting can narrow it. Kix does not check the access of people.",
        required_rules: NETWORK_RULES,
    },
    Control {
        id: "art.9.4.e",
        title: "ICT change management",
        narrative: "Kix identifies each build by a hash of its content, and `provenance.json` names the builder. Kix does not check who approved or tested a change.",
        required_rules: &[],
    },
    Control {
        id: "art.10",
        title: "Detection",
        narrative: "`kix status --check drift` compares each live object with what Kix applied, and names the fields that changed. The build holds the monitors and alerts of the packages that ship them. No rule requires them.",
        required_rules: &[],
    },
    Control {
        id: "art.11",
        title: "Response and recovery",
        narrative: "`kix rollback` deploys an earlier build again. Kix does not test recovery.",
        required_rules: &[],
    },
    Control {
        id: "art.12",
        title: "Backup policies and procedures, restoration and recovery procedures and methods",
        narrative: "Kix does not check whether stateful packages have a backup.",
        required_rules: &[],
    },
    Control {
        id: "art.28.3",
        title: "Register of information on ICT third-party services",
        narrative: "`sbom.json` lists the packages, the container images in their manifests, and the Nix flake inputs. Kix does not know your contracts.",
        required_rules: &[],
    },
];

static NIS2: &[Control] = &[
    Control {
        id: "art.21.2.a",
        title: "Policies on risk analysis and information system security",
        narrative: "The `scorecard` settings of the cluster say which security rules apply, and why a rule is off. Kix does not analyze risks.",
        required_rules: &[],
    },
    Control {
        id: "art.21.2.c",
        title: "Business continuity, backup management, disaster recovery, and crisis management",
        narrative: "`kix rollback` deploys an earlier build again. Kix does not check whether stateful packages have a backup.",
        required_rules: &[],
    },
    Control {
        id: "art.21.2.d",
        title: "Supply chain security",
        narrative: "`sbom.json` lists the packages, the container images in their manifests, and the Nix flake inputs. `provenance.json` names the builder, and `flake.lock` pins the inputs.",
        required_rules: &[],
    },
    Control {
        id: "art.21.2.e",
        title: "Security in acquisition, development, and maintenance",
        narrative: "The scorecard's security rules check the configuration of every workload. The SBOM lists every container image, for a vulnerability scanner to read. Kix scans nothing itself, and does not check how you buy or develop software.",
        required_rules: &["security."],
    },
    Control {
        id: "art.21.2.h",
        title: "Cryptography and encryption",
        narrative: "Kix does not check encryption in transit or at rest.",
        required_rules: &[],
    },
];

fn build_markdown_summary(
    graph: &StoreGraph,
    scorecard: Option<&Scorecard>,
    framework: ComplianceFramework,
) -> String {
    let activation_hash = shared::activation_identity_hash(graph);
    let controls = framework_controls(framework);

    let mut s = String::new();
    s.push_str(&format!(
        "# kix compliance audit — cluster `{}`\n\n",
        graph.cluster_name
    ));
    s.push_str(&format!("**Framework:** {}\n", framework_label(framework)));
    s.push_str(&format!("**Activation:** `{activation_hash}`\n"));
    s.push_str(&format!("**Generated:** {}\n\n", shared::now_rfc3339()));

    s.push_str("## Summary\n\n");
    s.push_str(&format!("- **Packages:** {}\n", graph.packages.len()));
    s.push_str(&format!("- **Resources:** {}\n", graph.resources.len()));
    s.push_str(&format!(
        "- **Scorecard findings:** {}\n\n",
        scorecard_summary(scorecard)
    ));

    s.push_str("## Evidence artifacts\n\n");
    s.push_str("| File | Format | Purpose |\n|---|---|---|\n");
    s.push_str("| `scorecard-results.sarif` | SARIF 2.1.0 | Static analysis findings (GitHub Code Scanning compatible) |\n");
    s.push_str("| `sbom.json` | CycloneDX 1.6 | Software Bill of Materials |\n");
    s.push_str("| `provenance.json` | in-toto / SLSA v1 | Build provenance attestation |\n");
    s.push_str("| `assessment-results.json` | OSCAL 1.1.2 | Control-to-evidence mapping |\n\n");

    s.push_str(&format!(
        "## {} control coverage\n\n",
        framework_label(framework)
    ));
    s.push_str("| Control | Title | Status | What Kix has for it |\n|---|---|---|---|\n");
    for c in controls {
        s.push_str(&format!(
            "| `{}` | {} | {} | {} |\n",
            c.id.to_uppercase(),
            c.title,
            c.status(scorecard).label(),
            c.narrative
        ));
    }
    s.push_str("\nA control is `satisfied` when the scorecard rules for it ran and reported no error or warning that is still open. `with exceptions` means that the cluster or a package accepted some of their findings, or that the cluster lowered them to `info`; the exceptions are listed below. A control is `not checked by Kix` when Kix has no rule for it, or when one of its rules did not run because the cluster turned it off or left it out.\n\n");

    let mut open: BTreeMap<&str, usize> = BTreeMap::new();
    for f in scorecard
        .iter()
        .flat_map(|s| &s.findings)
        .filter(|f| is_open(f))
    {
        *open.entry(text(f, "rule")).or_default() += 1;
    }
    if !open.is_empty() {
        s.push_str("## Open findings\n\n`scorecard-results.sarif` holds each finding.\n\n");
        for (rule, count) in open {
            s.push_str(&format!("- `{rule}`: {count}\n"));
        }
        s.push('\n');
    }

    // Some rules belong to no control of the framework. The report still names
    // what someone accepted of them.
    let excepted = scorecard.map_or_else(Vec::new, |s| exceptions(s, |_| true));
    if !excepted.is_empty() {
        s.push_str("## Exceptions\n\n");
        for line in excepted {
            s.push_str(&format!("- {line}\n"));
        }
        s.push('\n');
    }

    s.push_str("---\n\n");
    s.push_str(&format!(
        "_Generated by `kix compliance audit`. See <{}how-to/policy-ci-and-compliance/generate-an-audit-bundle/>._\n",
        kix::manifest::keys::DOCS_URL
    ));
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    const FRAMEWORKS: [ComplianceFramework; 4] = [
        ComplianceFramework::Soc2,
        ComplianceFramework::Iso27001,
        ComplianceFramework::Dora,
        ComplianceFramework::Nis2,
    ];

    /// Read the names of the scorecard rules from the library's source. Each
    /// rule is an attribute of `kix/lib/rules/<category>.nix`, indented by two
    /// spaces.
    fn rule_names() -> Vec<String> {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../kix/lib/rules");
        let mut names = Vec::new();
        for category in ["architecture", "governance", "reliability", "security"] {
            let source = fs::read_to_string(dir.join(format!("{category}.nix"))).unwrap();
            for line in source.lines() {
                let Some((name, _)) = line.strip_prefix("  ").and_then(|l| l.split_once(" = "))
                else {
                    continue;
                };
                if name.starts_with(|c: char| c.is_ascii_lowercase()) {
                    names.push(format!("{category}.{name}"));
                }
            }
        }
        names
    }

    #[test]
    fn every_required_rule_exists() {
        let names = rule_names();
        assert!(names.contains(&"security.nonRoot".into()), "{names:?}");
        for framework in FRAMEWORKS {
            for c in framework_controls(framework) {
                for prefix in c.required_rules {
                    assert!(
                        names.iter().any(|n| n.starts_with(prefix)),
                        "control {} names '{prefix}', and no scorecard rule begins so: {names:?}",
                        c.id
                    );
                }
            }
        }
    }

    /// Return a report with one finding of `severity` for `rule`, where the
    /// rules `rules` ran and `off` are off.
    fn report(severity: &str, rules: &[&str], off: &[&str]) -> Scorecard {
        let off: Vec<Value> = off.iter().map(|r| json!({ "rule": r })).collect();
        Scorecard::deserialize(json!({
            "findings": [{ "rule": "security.nonRoot", "severity": severity }],
            "accepted": [],
            "rules": rules,
            "rulesOff": off,
        }))
        .unwrap()
    }

    #[test]
    fn a_control_is_satisfied_only_when_its_rules_ran_and_found_nothing() {
        let security = SOC2.iter().find(|c| c.id == "cc6.8").unwrap();
        let without_rule = SOC2.iter().find(|c| c.id == "cc7.2").unwrap();
        let ran = CONTAINER_RULES;
        let status = |s: Scorecard| security.status(Some(&s));
        assert_eq!(status(report("info", ran, &[])), Status::Satisfied);
        assert_eq!(status(report("warning", ran, &[])), Status::NotSatisfied);
        assert_eq!(status(report("error", ran, &[])), Status::NotSatisfied);
        assert_eq!(status(report("info", &ran[1..], &[])), Status::NotChecked);
        assert_eq!(
            status(report("info", ran, &["security.readOnlyRootfs"])),
            Status::NotChecked
        );
        assert_eq!(
            status(report("info", &["reliability.hasLivenessProbe"], &[])),
            Status::NotChecked
        );
        assert_eq!(security.status(None), Status::NotChecked);
        assert_eq!(
            without_rule.status(Some(&report("info", ran, &[]))),
            Status::NotChecked
        );
    }

    #[test]
    fn a_control_names_its_exceptions() {
        let mut s = report("info", CONTAINER_RULES, &[]);
        s.findings = vec![
            json!({ "rule": "security.noLatestTag", "severity": "info", "defaultSeverity": "warning" }),
            json!({ "rule": "security.hasImageDigest", "severity": "info", "defaultSeverity": "info" }),
            json!({ "rule": "security.nonRoot", "severity": "info", "defaultSeverity": "warning", "detail": true }),
        ];
        let accepted = json!({
            "rule": "security.nonRoot",
            "accepted": { "by": "cluster", "reason": "The image\n  needs root.\n" },
        });
        let other = json!({
            "rule": "reliability.hasLivenessProbe",
            "accepted": { "by": "package", "reason": "x" },
        });
        s.accepted = vec![accepted.clone(), accepted, other];
        let control = SOC2.iter().find(|c| c.id == "cc6.8").unwrap();
        assert_eq!(control.status(Some(&s)), Status::SatisfiedWithExceptions);
        assert_eq!(control.status(Some(&s)).oscal_state(), "satisfied");
        assert_eq!(
            exceptions(&s, |r| control.has_rule(r)),
            [
                "`security.noLatestTag`, 1 finding lowered from warning to info",
                "`security.nonRoot`, 2 findings accepted by the cluster: The image needs root.",
            ]
        );
    }

    #[test]
    fn a_report_without_its_fields_is_refused() {
        assert!(Scorecard::deserialize(json!({ "findings": [] })).is_err());
    }
}
