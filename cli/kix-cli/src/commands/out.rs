//! `kix out`: print an instance's exported `out` values or package parts.

use std::collections::BTreeMap;

use kix::eval::nix::{InstanceOut, OutEntry, eval_instance_out};
use miette::{Result, miette};
use serde::Serialize;
use serde_json::Value;

use crate::cli::{OutArgs, OutputFormat};
use crate::output::{self, CommandResponse};

use super::CommandContext;

/// The `out` attributes of one instance, printed by `kix out <cluster> <instance>`.
#[derive(Serialize, schemars::JsonSchema)]
pub(crate) struct OutSummaryResponse {
    pub namespace: String,
    pub instance: String,
    pub attributes: BTreeMap<String, OutEntry>,
}

impl CommandResponse for OutSummaryResponse {
    fn text(&self) -> String {
        if self.attributes.is_empty() {
            return format!(
                "{}/{} exports no `out` attributes.",
                self.namespace, self.instance
            );
        }
        let mut table = comfy_table::Table::new();
        table.load_preset(comfy_table::presets::NOTHING);
        table.set_header(["ATTRIBUTE", "VALUE"]);
        for (key, entry) in &self.attributes {
            table.add_row([key.as_str(), &format_entry(entry)]);
        }
        table.to_string()
    }
}

/// The `raw` package parts of one instance, printed by `kix out <cluster> <instance> --parts`.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(transparent)]
pub(crate) struct OutPartsResponse {
    pub parts: Vec<String>,
}

impl CommandResponse for OutPartsResponse {
    fn text(&self) -> String {
        self.parts.join("\n")
    }
}

/// A single `out` attribute value, printed by `kix out <cluster> <instance> <field>`.
///
/// In text mode, strings print raw (without quotes) and structured values
/// (objects, arrays, numbers, booleans, null) print pretty-printed JSON so
/// commands such as `kix out my-cluster karpenter iamPolicies > iam.json`
/// produce valid JSON without extra flags.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(transparent)]
struct OutValueResponse(Value);

impl CommandResponse for OutValueResponse {
    fn text(&self) -> String {
        match &self.0 {
            Value::String(s) => s.clone(),
            other => serde_json::to_string_pretty(other).unwrap_or_default(),
        }
    }

    fn render(&self, format: OutputFormat) -> Result<String> {
        output::render(self, format)
    }
}

fn format_entry(entry: &OutEntry) -> String {
    match entry {
        OutEntry::String { value } => value.clone(),
        OutEntry::Int { value } => value.to_string(),
        OutEntry::Float { value } => value.to_string(),
        OutEntry::Bool { value } => value.to_string(),
        OutEntry::Null => "null".to_string(),
        OutEntry::List { length } => format!("[{length} items]"),
        OutEntry::Set { keys } => {
            if keys.is_empty() {
                "{}".to_string()
            } else {
                format!("{{ {} }}", keys.join(", "))
            }
        }
        OutEntry::Function => "<function>".to_string(),
    }
}

pub fn run(args: &OutArgs, ctx: &mut CommandContext) -> Result<()> {
    let field_segments: Option<Vec<&str>> = match &args.field {
        Some(raw) => {
            let segs: Vec<&str> = raw.split('.').collect();
            if segs.iter().any(|s| s.is_empty()) {
                return Err(miette!(
                    "'{raw}' is not a valid field path. Use dot-separated attribute names such as `name` or `credentials.secretName`."
                ));
            }
            Some(segs)
        }
        None => None,
    };

    let flake_path = super::project_to_evaluate(&ctx.global.flake)?;
    let spinner = output::spinner(format!("Evaluating cluster '{}'...", args.cluster));
    let status = |msg: &str| {
        if let Some(sp) = &spinner {
            sp.set_message(msg.to_string());
        }
    };

    let eval_result = eval_instance_out(
        &flake_path,
        &args.cluster,
        &args.instance,
        field_segments.as_deref(),
        args.parts,
        &ctx.global.input_overrides(),
        &status,
    );
    if let Some(sp) = &spinner {
        sp.finish_and_clear();
    }

    let result = match eval_result {
        Ok(r) => r,
        Err(kix::eval::error::KixEvalError::ClusterNotFound { name }) => {
            return Err(miette!("{}", ctx.cluster_not_found(name)));
        }
        Err(e) => return Err(miette!("{e}")),
    };

    match result {
        InstanceOut::Summary {
            namespace,
            instance,
            attributes,
        } => output::result(&OutSummaryResponse {
            namespace,
            instance,
            attributes,
        }),
        InstanceOut::Parts { parts, .. } => output::result(&OutPartsResponse { parts }),
        InstanceOut::Value { value, .. } => output::result(&OutValueResponse(value)),
        InstanceOut::InstanceNotFound { available } => {
            if available.is_empty() {
                Err(miette!(
                    "instance '{}' not found: cluster '{}' defines no instances.",
                    args.instance,
                    args.cluster
                ))
            } else {
                Err(miette!(
                    "instance '{}' not found in cluster '{}'.\n\
                     Available instances: {}\n\
                     Next: pass an instance name or `<namespace>/<name>` from the list above.",
                    args.instance,
                    args.cluster,
                    available.join(", ")
                ))
            }
        }
        InstanceOut::InstanceAmbiguous { matches } => Err(miette!(
            "instance '{}' matches more than one namespace in cluster '{}': {}.\n\
             Next: qualify it as `<namespace>/<name>`.",
            args.instance,
            args.cluster,
            matches.join(", ")
        )),
        InstanceOut::FieldNotFound {
            namespace,
            instance,
            segment,
            available,
        } => {
            let field = args.field.as_deref().unwrap_or("");
            if available.is_empty() {
                Err(miette!(
                    "instance '{namespace}/{instance}' has no `out.{field}` (attribute '{segment}' is missing)."
                ))
            } else {
                Err(miette!(
                    "instance '{namespace}/{instance}' has no `out.{field}` (attribute '{segment}' is missing).\n\
                     Available attributes: {}",
                    available.join(", ")
                ))
            }
        }
        InstanceOut::FieldIsFunction {
            namespace,
            instance,
        } => {
            let field = args.field.as_deref().unwrap_or("");
            Err(miette!(
                "`out.{field}` on '{namespace}/{instance}' is a Nix function and cannot be printed as data."
            ))
        }
        InstanceOut::FieldContainsFunctions {
            namespace,
            instance,
            keys,
        } => {
            let field = args.field.as_deref().unwrap_or("");
            if keys.is_empty() {
                Err(miette!(
                    "`out.{field}` on '{namespace}/{instance}' contains Nix functions and cannot be printed as data."
                ))
            } else {
                Err(miette!(
                    "`out.{field}` on '{namespace}/{instance}' contains Nix functions and cannot be printed as a whole.\n\
                     Keys under `out.{field}`: {}\n\
                     Next: select a data attribute underneath it, such as `{field}.<key>`.",
                    keys.join(", ")
                ))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn value_response_prints_raw_string_in_text_and_json_for_objects() {
        assert_eq!(OutValueResponse(json!("production")).text(), "production");
        assert_eq!(
            OutValueResponse(json!("production"))
                .render(OutputFormat::Json)
                .unwrap(),
            "\"production\""
        );
        let obj = OutValueResponse(json!({ "Version": "2012-10-17" }));
        assert_eq!(obj.text(), "{\n  \"Version\": \"2012-10-17\"\n}");
    }

    #[test]
    fn summary_response_formats_all_entry_kinds() {
        let mut attributes = BTreeMap::new();
        attributes.insert(
            "name".into(),
            OutEntry::String {
                value: "production".into(),
            },
        );
        attributes.insert("port".into(), OutEntry::Int { value: 8080 });
        attributes.insert(
            "iamPolicies".into(),
            OutEntry::Set {
                keys: vec!["controller".into(), "interruption".into()],
            },
        );
        attributes.insert("mkRule".into(), OutEntry::Function);
        let resp = OutSummaryResponse {
            namespace: "how-to-app".into(),
            instance: "production".into(),
            attributes,
        };
        let text = resp.text();
        assert!(text.contains("production"), "{text}");
        assert!(text.contains("8080"), "{text}");
        assert!(text.contains("{ controller, interruption }"), "{text}");
        assert!(text.contains("<function>"), "{text}");
    }
}
