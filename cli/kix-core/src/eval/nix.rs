//! `nix` and `nix-store` subprocess execution against the Nix store.
//!
//! [`output`] runs a command and converts any failure into a
//! [`NixCommandError`] that records the command line, exit status, and stderr.
//! [`super::cli_backend`] also runs its `nix eval` calls through [`output`].

use std::collections::{BTreeMap, HashMap};
use std::ffi::OsStr;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::sync::Mutex;

use super::error::KixEvalError;
use super::store_graph::store_name;
use crate::project::BuilderKind;
use crate::runtime::{self, RuntimeError, Tool, Want};
use crate::version::policy::LibraryVersion;

/// A `nix` or `nix-store` command that did not run, or exited non-zero.
#[derive(Debug)]
pub struct NixCommandError {
    /// The command line, quoted as a shell would need it.
    pub command: String,
    /// The directory it ran in, when that was set.
    pub dir: Option<PathBuf>,
    /// `None` when the command did not start.
    pub status: Option<ExitStatus>,
    /// Its stderr, or why it did not start.
    pub stderr: String,
    /// Show only Nix's error, without the command line. Set by
    /// [`NixCommandError::brief`] for an evaluation error the reader caused.
    pub brief: bool,
}

impl std::fmt::Display for NixCommandError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.brief {
            let text = self.stderr.trim();
            return write!(
                f,
                "{}",
                text.strip_prefix("error:").unwrap_or(text).trim_start()
            );
        }
        write!(f, "`{}`", self.command)?;
        if let Some(dir) = &self.dir {
            write!(f, " in {}", dir.display())?;
        }
        match self.status {
            Some(status) => write!(f, " failed ({status}): {}", self.stderr.trim()),
            None => write!(f, " did not run: {}", self.stderr),
        }
    }
}

impl std::error::Error for NixCommandError {}

/// Return a command that runs `tool`, a Nix program, as this run's Nix
/// runner chooses it ([`runtime::tool`]).
pub(crate) fn command(tool: Tool) -> Result<Command, NixCommandError> {
    runtime::tool(tool, Want::Shipped).map_err(|e: RuntimeError| NixCommandError {
        command: tool.binary().to_string(),
        dir: None,
        status: None,
        stderr: e.to_string(),
        brief: false,
    })
}

impl NixCommandError {
    fn new(cmd: &Command, status: Option<ExitStatus>, stderr: String) -> Self {
        let quote = |arg: &OsStr| {
            let arg = arg.to_string_lossy();
            let plain = !arg.is_empty()
                && arg
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || "-_./:=@,+%#".contains(c));
            if plain {
                arg.into_owned()
            } else {
                format!("'{}'", arg.replace('\'', r"'\''"))
            }
        };
        Self {
            command: std::iter::once(cmd.get_program())
                .chain(cmd.get_args())
                .map(quote)
                .collect::<Vec<_>>()
                .join(" "),
            dir: cmd.get_current_dir().map(Path::to_path_buf),
            status,
            stderr,
            brief: false,
        }
    }

    /// Shorten this error for a reader who did not ask for `-v`: show Nix's
    /// error without the command line, and cut the stack trace to the frames
    /// in the project at `flake_path` ([`shorten_trace`]).
    fn brief(&mut self, flake_path: &Path) {
        self.brief = true;
        self.stderr = shorten_trace(&self.stderr, &project_roots(flake_path));
    }
}

/// Run `cmd` and return its stdout, or return a [`NixCommandError`] if it
/// fails to start or exits non-zero.
pub(crate) fn output(cmd: &mut Command) -> Result<Vec<u8>, NixCommandError> {
    let out = cmd
        .output()
        .map_err(|e| NixCommandError::new(cmd, None, e.to_string()))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).into_owned();
        return Err(NixCommandError::new(cmd, Some(out.status), stderr));
    }
    Ok(out.stdout)
}

/// Return the Nix system this binary was built for, which is the system Kix
/// looks a flake's outputs up under.
pub fn current_system() -> &'static str {
    if cfg!(all(target_arch = "x86_64", target_os = "linux")) {
        "x86_64-linux"
    } else if cfg!(all(target_arch = "aarch64", target_os = "linux")) {
        "aarch64-linux"
    } else if cfg!(all(target_arch = "x86_64", target_os = "macos")) {
        "x86_64-darwin"
    } else if cfg!(all(target_arch = "aarch64", target_os = "macos")) {
        "aarch64-darwin"
    } else {
        "x86_64-linux"
    }
}

/// What a flake lacks at the place Kix read its outputs.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Missing {
    /// The flake has no `legacyPackages` for this binary's system. It has
    /// them for `provided`, which is empty for a flake with no Kix outputs.
    System { provided: Vec<String> },
    /// `legacyPackages.<system>` lacks the output the lookup reads, such as
    /// `kixClusters`.
    Output,
    /// The clusters output lacks the cluster.
    Cluster,
    /// The cluster lacks the field the lookup reads.
    Field,
}

impl Missing {
    /// Return the error for a lookup of `field` of the cluster
    /// `cluster_name`. Every Kix library this Kix runs writes each field Kix
    /// reads for every cluster, so a listed cluster without one is a bug in
    /// the library.
    pub(crate) fn into_cluster_error(self, cluster_name: &str, field: &str) -> KixEvalError {
        if let Some(err) = self.other_systems() {
            return err;
        }
        match self {
            Missing::Field => KixEvalError::Internal {
                summary: "cluster evaluation produced no build output",
                library: true,
                detail: format!("cluster '{cluster_name}' has no `{field}` attribute"),
            },
            _ => KixEvalError::not_found(cluster_name),
        }
    }

    /// Return the error for a flake that has its Kix outputs for other
    /// systems only, or `None` when something else is missing.
    pub(crate) fn other_systems(&self) -> Option<KixEvalError> {
        match self {
            Missing::System { provided } if !provided.is_empty() => {
                Some(KixEvalError::SystemNotProvided {
                    system: current_system().to_string(),
                    provided: provided.clone(),
                })
            }
            _ => None,
        }
    }
}

/// The JSON that [`outputs_fn`] returns.
#[derive(serde::Deserialize)]
struct Answer<T> {
    value: Option<T>,
    missing: Option<String>,
    #[serde(default)]
    provided: Vec<String>,
}

/// Parse the JSON that [`outputs_fn`] returns.
fn parse_answer<T: serde::de::DeserializeOwned>(json: &[u8]) -> Result<Result<T, Missing>, String> {
    let answer: Answer<T> = serde_json::from_slice(json).map_err(|e| e.to_string())?;
    Ok(match (answer.value, answer.missing.as_deref()) {
        (Some(value), None) => Ok(value),
        (None, Some("system")) => Err(Missing::System {
            provided: answer.provided,
        }),
        (None, Some("output")) => Err(Missing::Output),
        (None, Some("cluster")) => Err(Missing::Cluster),
        (None, Some("field")) => Err(Missing::Field),
        (_, other) => {
            return Err(format!(
                "expected exactly one of `value` and `missing` (\"system\", \"output\", \"cluster\", or \"field\") in JSON, got `missing` = {other:?}"
            ));
        }
    })
}

/// Return the Nix function, for `nix eval --apply`, that reads `body` from
/// a flake's outputs.
///
/// `body` is a Nix expression over `here`, the flake's `legacyPackages` for
/// this system. It returns `{ value = ...; }`, or `{ missing = "..."; }`
/// with a name [`parse_answer`] knows.
///
/// Kix always evaluates the whole flake (the installable `<flake>#.`) and
/// selects inside this function. Nix reports an attribute path it cannot
/// follow as an attribute the flake does not provide, and it does so too
/// when a type error stops the evaluation of an attribute on the path. A
/// selection inside the function fails with the evaluation error itself,
/// and the function reports what is absent as data.
pub(crate) fn outputs_fn(body: &str) -> String {
    let system = current_system();
    format!(
        "outputs: let all = outputs.legacyPackages or {{ }}; in \
         if !(all ? \"{system}\") \
         then {{ missing = \"system\"; provided = builtins.attrNames all; }} \
         else let here = all.\"{system}\"; in {body}"
    )
}

/// Return the body for [`outputs_fn`] that reads `field` of the cluster
/// `cluster_name`. The caller checks the name with
/// [`is_valid_cluster_name`].
pub(crate) fn cluster_field(cluster_name: &str, field: &str) -> String {
    let clusters = clusters_attr();
    format!(
        "if !(here ? {clusters}) then {{ missing = \"output\"; }} \
         else if !(here.{clusters} ? \"{cluster_name}\") then {{ missing = \"cluster\"; }} \
         else let cluster = here.{clusters}.\"{cluster_name}\"; in \
         if cluster ? {field} then {{ value = cluster.{field}; }} else {{ missing = \"field\"; }}"
    )
}

/// Return the installable that names every output of `flake`.
pub(crate) fn all_outputs(flake: &str) -> String {
    format!("{flake}#.")
}

/// Evaluate `body` ([`outputs_fn`]) against the outputs of `flake` and
/// return its value, or what the flake lacks. `dir` is the working
/// directory for a relative `flake`.
pub(crate) fn read_outputs<T: serde::de::DeserializeOwned>(
    flake: &str,
    dir: Option<&Path>,
    input_overrides: &[(String, String)],
    body: &str,
) -> Result<Result<T, Missing>, KixEvalError> {
    let mut cmd = command(Tool::Nix)?;
    cmd.args([
        "eval",
        "--json",
        &all_outputs(flake),
        "--apply",
        &outputs_fn(body),
        "--extra-experimental-features",
        "nix-command flakes pipe-operators",
    ]);
    for (name, url) in input_overrides {
        cmd.arg("--override-input").arg(name).arg(url);
    }
    if let Some(dir) = dir {
        cmd.current_dir(dir);
    }
    let out = output(&mut cmd)
        .map_err(|e| failed_evaluation(e, dir.unwrap_or_else(|| Path::new("."))))?;
    parse_answer(&out).map_err(|e| KixEvalError::Internal {
        summary: "could not read evaluated data from the project",
        library: false,
        detail: format!("evaluating `{body}` returned unexpected JSON: {e}"),
    })
}

/// Return a Nix system that is not the one the tests run on.
#[cfg(test)]
pub(crate) fn other_system() -> &'static str {
    if current_system() == "aarch64-darwin" {
        "x86_64-linux"
    } else {
        "aarch64-darwin"
    }
}

/// The most evaluations [`eval_with_helm`] runs. Each one after the first
/// follows a Helm fetch or render, so this bounds the charts a cluster can
/// render on its first build.
const MAX_EVALUATIONS: usize = 200;

/// Evaluate the `activationIndex` of `cluster_name` and return its store path.
///
/// The index names the Activation record, `kix-packages.json`, and the
/// cluster's other files ([`super::build_files::BuildFiles`]). Each is a
/// `builtins.toFile` path, so evaluation writes them all to the store and
/// nothing is built. [`crate::build_source::Build::of_flake`] then loads and
/// stamps the graph.
///
/// `status_fn` is called with progress lines from Nix as they arrive,
/// allowing the caller to update a spinner or progress bar.
pub fn eval_activation_index(
    flake_path: &Path,
    cluster_name: &str,
    input_overrides: &[(String, String)],
    status_fn: &dyn Fn(&str),
) -> Result<PathBuf, KixEvalError> {
    let index: String = eval_cluster_field(
        flake_path,
        cluster_name,
        "activationIndex",
        input_overrides,
        status_fn,
    )?;
    index_path(cluster_name, &index)
}

/// Escape `s` as a Nix double-quoted string literal so arbitrary user input
/// cannot inject Nix syntax or `${...}` interpolation.
fn nix_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '$' => out.push_str("\\$"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// Summary of one attribute on an instance's `out` set.
#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize, schemars::JsonSchema)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum OutEntry {
    String { value: String },
    Int { value: i64 },
    Float { value: f64 },
    Bool { value: bool },
    Null,
    List { length: usize },
    Set { keys: Vec<String> },
    Function,
}

/// Result of inspecting an instance's `out` attributes or `raw` parts via
/// [`eval_instance_out`].
#[derive(Debug, Clone, PartialEq, serde::Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum InstanceOut {
    Summary {
        namespace: String,
        instance: String,
        attributes: BTreeMap<String, OutEntry>,
    },
    Parts {
        namespace: String,
        instance: String,
        parts: Vec<String>,
    },
    Value {
        namespace: String,
        instance: String,
        value: serde_json::Value,
    },
    InstanceNotFound {
        available: Vec<String>,
    },
    InstanceAmbiguous {
        matches: Vec<String>,
    },
    FieldNotFound {
        namespace: String,
        instance: String,
        segment: String,
        available: Vec<String>,
    },
    FieldIsFunction {
        namespace: String,
        instance: String,
    },
    FieldContainsFunctions {
        namespace: String,
        instance: String,
        keys: Vec<String>,
    },
}

/// Build the Nix body for [`outputs_fn`] that inspects an instance's `out`
/// attributes, a single dotted field under `out`, or its `raw` part names.
fn instance_out_body(
    cluster_name: &str,
    instance: &str,
    field: Option<&[&str]>,
    parts: bool,
) -> String {
    let clusters = clusters_attr();
    let (ns_expr, name_expr) = match instance.split_once('/') {
        Some((ns, name)) => (nix_string(ns), nix_string(name)),
        None => ("null".to_string(), nix_string(instance)),
    };
    let field_expr = match field {
        Some(segs) => format!(
            "[ {} ]",
            segs.iter()
                .map(|s| nix_string(s))
                .collect::<Vec<_>>()
                .join(" ")
        ),
        None => "null".to_string(),
    };
    let parts_expr = if parts { "true" } else { "false" };

    format!(
        r#"if !(here ? {clusters}) then {{ missing = "output"; }}
else if !(here.{clusters} ? "{cluster_name}") then {{ missing = "cluster"; }}
else let
  cluster = here.{clusters}."{cluster_name}";
in if !(cluster ? instances) then {{ missing = "field"; }}
else let
  instances = cluster.instances;
  wantNs = {ns_expr};
  wantName = {name_expr};
  wantField = {field_expr};
  wantParts = {parts_expr};
  allKeys = builtins.concatLists (map (ns:
    map (n: "${{ns}}/${{n}}") (builtins.attrNames instances.${{ns}})
  ) (builtins.attrNames instances));
  resolved =
    if wantNs != null then
      if (instances ? ${{wantNs}}) && (instances.${{wantNs}} ? ${{wantName}})
      then {{ ok = true; ns = wantNs; name = wantName; inst = instances.${{wantNs}}.${{wantName}}; }}
      else {{ ok = false; result = {{ status = "instance_not_found"; available = allKeys; }}; }}
    else let
      matching = builtins.filter (ns: instances.${{ns}} ? ${{wantName}}) (builtins.attrNames instances);
      count = builtins.length matching;
    in
      if count == 0 then {{ ok = false; result = {{ status = "instance_not_found"; available = allKeys; }}; }}
      else if count > 1 then {{ ok = false; result = {{ status = "instance_ambiguous"; matches = map (ns: "${{ns}}/${{wantName}}") matching; }}; }}
      else let ns = builtins.head matching; in {{ ok = true; inherit ns; name = wantName; inst = instances.${{ns}}.${{wantName}}; }};
  describe = v:
    let t = builtins.typeOf v; in
    if t == "lambda" then {{ kind = "function"; }}
    else if t == "string" then {{ kind = "string"; value = builtins.unsafeDiscardStringContext v; }}
    else if t == "path" then {{ kind = "string"; value = builtins.unsafeDiscardStringContext (toString v); }}
    else if t == "int" || t == "float" || t == "bool" then {{ kind = t; value = v; }}
    else if t == "null" then {{ kind = "null"; }}
    else if t == "list" then {{ kind = "list"; length = builtins.length v; }}
    else if t == "set" then
      if v ? outPath then {{ kind = "string"; value = builtins.unsafeDiscardStringContext (toString v); }}
      else {{ kind = "set"; keys = builtins.attrNames v; }}
    else {{ kind = "string"; value = "<${{t}}>"; }};
  hasFn = v:
    let t = builtins.typeOf v; in
    if t == "lambda" then true
    else if t == "list" then builtins.any hasFn v
    else if t == "set" && !(v ? outPath) then builtins.any hasFn (builtins.attrValues v)
    else false;
  discard = v:
    let t = builtins.typeOf v; in
    if t == "string" then builtins.unsafeDiscardStringContext v
    else if t == "path" then builtins.unsafeDiscardStringContext (toString v)
    else if t == "list" then map discard v
    else if t == "set" then
      if v ? outPath then builtins.unsafeDiscardStringContext (toString v)
      else builtins.mapAttrs (_: discard) v
    else v;
  walk = cur: segs:
    if segs == [] then {{ found = true; value = cur; }}
    else let
      head = builtins.head segs;
      tail = builtins.tail segs;
    in
      if builtins.typeOf cur == "set" && !(cur ? outPath) && (cur ? ${{head}})
      then walk cur.${{head}} tail
      else {{
        found = false;
        segment = head;
        available = if builtins.typeOf cur == "set" && !(cur ? outPath) then builtins.attrNames cur else [];
      }};
in {{
  value =
    if !resolved.ok then resolved.result
    else if wantParts then {{
      status = "parts";
      namespace = resolved.ns;
      instance = resolved.name;
      parts = builtins.attrNames (resolved.inst.raw or {{}});
    }}
    else if wantField == null then {{
      status = "summary";
      namespace = resolved.ns;
      instance = resolved.name;
      attributes = builtins.mapAttrs (_: describe) (resolved.inst.out or {{}});
    }}
    else let
      step = walk (resolved.inst.out or {{}}) wantField;
    in
      if !step.found then {{
        status = "field_not_found";
        namespace = resolved.ns;
        instance = resolved.name;
        inherit (step) segment available;
      }}
      else if builtins.typeOf step.value == "lambda" then {{
        status = "field_is_function";
        namespace = resolved.ns;
        instance = resolved.name;
      }}
      else if hasFn step.value then {{
        status = "field_contains_functions";
        namespace = resolved.ns;
        instance = resolved.name;
        keys = if builtins.typeOf step.value == "set" then builtins.attrNames step.value else [];
      }}
      else {{
        status = "value";
        namespace = resolved.ns;
        instance = resolved.name;
        value = discard step.value;
      }};
}}"#
    )
}

/// Evaluate an instance's `out` attributes, a dotted field under `out`, or
/// its `raw` part names using Kix's configured Nix runner.
pub fn eval_instance_out(
    flake_path: &Path,
    cluster_name: &str,
    instance: &str,
    field: Option<&[&str]>,
    parts: bool,
    input_overrides: &[(String, String)],
    status_fn: &dyn Fn(&str),
) -> Result<InstanceOut, KixEvalError> {
    if !is_valid_cluster_name(cluster_name) {
        return Err(KixEvalError::not_found(cluster_name));
    }

    let library = check_library(flake_path, input_overrides)?;
    let body = instance_out_body(cluster_name, instance, field, parts);
    let flake_ref = all_outputs(".");
    let apply = format!("outputs: builtins.toJSON (({}) outputs)", outputs_fn(&body));

    status_fn(&format!("Evaluating cluster '{cluster_name}'..."));

    let answer = eval_with_helm(
        flake_path,
        &[&flake_ref, "--apply", &apply],
        input_overrides,
        &library,
        status_fn,
    )?;
    parse_answer::<InstanceOut>(answer.as_bytes())
        .map_err(|e| KixEvalError::Internal {
            summary: "could not read instance output from the cluster",
            library: false,
            detail: e,
        })?
        .map_err(|missing| missing.into_cluster_error(cluster_name, "instances"))
}

/// Evaluate `field` of the cluster `cluster_name`.
///
/// When evaluation stops at a Helm chart that is not in Kix's local store yet,
/// Kix fetches or renders it ([`super::helm`]) and evaluates again.
pub(crate) fn eval_cluster_field<T: serde::de::DeserializeOwned>(
    flake_path: &Path,
    cluster_name: &str,
    field: &str,
    input_overrides: &[(String, String)],
    status_fn: &dyn Fn(&str),
) -> Result<T, KixEvalError> {
    if !is_valid_cluster_name(cluster_name) {
        return Err(KixEvalError::not_found(cluster_name));
    }

    let library = check_library(flake_path, input_overrides)?;

    let flake_ref = all_outputs(".");
    // `--raw` prints a string, so the function returns its answer as JSON.
    let apply = format!(
        "outputs: builtins.toJSON (({}) outputs)",
        outputs_fn(&cluster_field(cluster_name, field))
    );

    tracing::info!(
        cluster = cluster_name,
        field,
        flake_path = %flake_path.display(),
        "evaluating cluster"
    );

    status_fn(&format!("Evaluating cluster '{cluster_name}'..."));

    let answer = eval_with_helm(
        flake_path,
        &[&flake_ref, "--apply", &apply],
        input_overrides,
        &library,
        status_fn,
    )?;
    parse_answer::<T>(answer.as_bytes())
        .map_err(|e| KixEvalError::Internal {
            summary: "could not read the cluster's build output",
            library: false,
            detail: e,
        })?
        .map_err(|missing| missing.into_cluster_error(cluster_name, field))
}

/// Run `nix eval --raw <args>` in `flake_path` and return what it prints.
/// When evaluation stops at a Helm chart that is not in Kix's local store yet,
/// fetch or render it ([`super::helm`]) and evaluate again.
///
/// Under the `nix` builder, Nix renders the charts itself, so this runs
/// `nix eval` once. `library` is the version of the project's Kix library,
/// which an error about a Helm version names.
pub fn eval_with_helm(
    flake_path: &Path,
    args: &[&str],
    input_overrides: &[(String, String)],
    library: &LibraryVersion,
    status_fn: &dyn Fn(&str),
) -> Result<String, KixEvalError> {
    if runtime::nix_runner() == runtime::NixRunner::System {
        let error = match eval_raw(flake_path, args, input_overrides, status_fn)? {
            Ok(stdout) => return Ok(stdout),
            Err(error) => error,
        };
        if let Some(e) = system_eval_error(&error.stderr) {
            return Err(e);
        }
        return Err(failed_evaluation(error, flake_path));
    }
    let mut realised = std::collections::HashSet::new();
    for _ in 0..MAX_EVALUATIONS {
        let started = std::time::SystemTime::now();
        let error = match eval_raw(flake_path, args, input_overrides, status_fn)? {
            Ok(stdout) => return Ok(stdout),
            Err(error) => error,
        };
        let pending = super::helm::pending(&error.stderr, started)?;
        if pending.is_empty() {
            return Err(failed_evaluation(error, flake_path));
        }
        // Check every Helm version before running any, so a project whose
        // library and Kix disagree learns which to move.
        if let Some((wanted, shipped)) = super::helm::unshipped(&pending)? {
            let mismatch = super::helm::HelmMismatch {
                library: library.clone(),
                wanted,
                kix: crate::version::running().clone(),
                shipped,
            };
            return Err(super::helm::HelmError::LibraryMismatch(Box::new(mismatch)).into());
        }
        for placeholder in pending {
            if !realised.insert(placeholder.out.clone()) {
                return Err(super::helm::HelmError::Stuck {
                    path: placeholder.out,
                }
                .into());
            }
            status_fn(&placeholder.describe());
            super::helm::realise(&placeholder)?;
        }
    }
    Err(KixEvalError::Internal {
        summary: "Helm chart rendering did not finish",
        library: true,
        detail: format!(
            "evaluating {} still requested Helm charts after {MAX_EVALUATIONS} rendering rounds",
            args.join(" ")
        ),
    })
}

/// Return the error for an evaluation that failed for a reason Kix does not
/// handle itself. Errors the Kix library wrote for a person come back from
/// their fields. Any other error is Nix's, shortened unless the reader asked
/// for `-v`.
fn failed_evaluation(mut error: NixCommandError, flake_path: &Path) -> KixEvalError {
    let verbose = tracing::enabled!(tracing::Level::INFO);
    if let Some(mut errors) = super::library_error::parse(&error.stderr) {
        if verbose {
            errors.trace = Some(error.stderr);
        }
        return KixEvalError::Library(errors);
    }
    if !verbose {
        error.brief(flake_path);
    }
    error.into()
}

/// Run `nix eval --raw <args>` in `flake_path`. Return its output, or the
/// failed command, whose stderr may name Helm placeholders.
///
/// The full stack trace is always on. Outside Linux, Nix refuses to build in
/// Kix's local store before it checks a derivation's system, and only the trace
/// names the output of the Helm placeholder it stopped at.
fn eval_raw(
    flake_path: &Path,
    args: &[&str],
    input_overrides: &[(String, String)],
    status_fn: &dyn Fn(&str),
) -> Result<Result<String, NixCommandError>, KixEvalError> {
    let mut cmd = command(Tool::Nix)?;
    cmd.args(["eval", "--raw", "--show-trace"])
        .args(args)
        .args([
            "--extra-experimental-features",
            "nix-command flakes pipe-operators",
        ]);
    for (name, url) in input_overrides {
        cmd.arg("--override-input").arg(name).arg(url);
    }
    cmd.current_dir(flake_path)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = cmd
        .spawn()
        .map_err(|e| NixCommandError::new(&cmd, None, e.to_string()))?;

    let stderr = child.stderr.take().unwrap();
    let mut stderr_lines = Vec::new();
    for line in BufReader::new(stderr).lines() {
        let Ok(line) = line else { continue };
        let trimmed = line.trim();
        if trimmed.starts_with("building") || trimmed.starts_with("copying") {
            status_fn(trimmed);
        }
        stderr_lines.push(line);
    }

    let output = child
        .wait_with_output()
        .map_err(|e| NixCommandError::new(&cmd, None, e.to_string()))?;

    if !output.status.success() {
        return Ok(Err(NixCommandError::new(
            &cmd,
            Some(output.status),
            stderr_lines.join("\n"),
        )));
    }
    Ok(Ok(String::from_utf8_lossy(&output.stdout).into_owned()))
}

/// Explain a failed evaluation under the `nix` builder whose cause Kix
/// knows: the machine's Nix forbids import from derivation, or evaluation
/// reached a Helm placeholder, which the library's nix route never writes.
fn system_eval_error(stderr: &str) -> Option<KixEvalError> {
    if stderr.contains("allow-import-from-derivation") && stderr.contains("disabled") {
        return Some(KixEvalError::ImportFromDerivationDisabled);
    }
    if stderr.contains(super::helm::PLACEHOLDER_SYSTEM) {
        let path = stderr
            .split(|c: char| c.is_whitespace() || "'\"`".contains(c))
            .find(|word| word.starts_with(super::store_path::STORE_DIR))
            .unwrap_or("unknown path")
            .to_string();
        return Some(KixEvalError::PlaceholderUnderNix { path });
    }
    None
}

/// Return whether `name` can name a cluster: one or more letters, digits,
/// hyphens, or underscores.
///
/// SECURITY: Kix splices a cluster name into flake attribute paths and into
/// the Nix string literal of `nix eval --apply`, so this check is the defense
/// against Nix expression injection. Every function that splices a name
/// calls it.
pub fn is_valid_cluster_name(name: &str) -> bool {
    !name.is_empty()
        && name
            .chars()
            .all(|c| c.is_alphanumeric() || c == '-' || c == '_')
}

/// Return the flake attribute under `legacyPackages.<system>` that holds the
/// clusters as this run's builder builds them. The two differ in how Helm
/// charts are rendered.
pub(crate) fn clusters_attr() -> &'static str {
    match runtime::builder() {
        BuilderKind::Nix => "kixClustersNix",
        BuilderKind::Kix | BuilderKind::Remote => "kixClusters",
    }
}

/// The key of a project in this run's caches: its path and the input
/// overrides it is evaluated with.
type ProjectKey = (PathBuf, Vec<(String, String)>);

/// Check, once per project in a run, that the project's Kix library read the same
/// builder from `kix.toml` as Kix did ([`crate::project::check_agreement`]),
/// and, unless the project uses a development library, that the library is
/// the running Kix ([`crate::version::policy::check_library`]). Return the
/// library's version for the errors that name it.
fn check_library(
    flake_path: &Path,
    input_overrides: &[(String, String)],
) -> Result<LibraryVersion, KixEvalError> {
    static CHECKED: Mutex<BTreeMap<ProjectKey, LibraryVersion>> = Mutex::new(BTreeMap::new());
    let key = (flake_path.to_path_buf(), input_overrides.to_vec());
    if let Some(library) = lock(&CHECKED).get(&key) {
        return Ok(library.clone());
    }
    let Some(origin) = runtime::builder_source() else {
        return Ok(LibraryVersion::Unknown);
    };
    // Read the lock before Nix evaluates the project, which writes a new
    // lock when `flake.nix` changed. Kix chose its version from this lock
    // before it parsed its arguments and refused a lock it cannot read, so
    // anything but a release here is a development library or a run that
    // skipped the choice.
    let pinned = crate::flake_lock::project_kix(flake_path, input_overrides);
    // A run that skipped the choice, such as one `kix upgrade` started,
    // still stops before Nix rewrites the lock.
    if let Err(e @ crate::flake_lock::LockError::TagMoved { .. }) = pinned {
        return Err(KixEvalError::TagMoved(e));
    }
    let facts = library_facts(flake_path, input_overrides)?;
    crate::project::check_agreement(runtime::builder(), &origin, facts.builder.as_deref())?;
    let library = facts.library_version();
    if let Ok(crate::flake_lock::ProjectKix::Release(pinned)) = pinned
        && let LibraryVersion::Known(library) = &library
    {
        crate::version::policy::check_library(crate::version::running(), &pinned, library)
            .map_err(KixEvalError::LibraryMismatch)?;
    }
    lock(&CHECKED).insert(key, library.clone());
    Ok(library)
}

/// Lock `cache`. A panic while it was held leaves a cache that is still
/// whole, so a poisoned lock is used as it is.
fn lock<T>(cache: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    cache
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// What the project's Kix library publishes about itself.
#[derive(Debug, Default, PartialEq, Eq, serde::Deserialize)]
struct LibraryFacts {
    /// The builder the library read from `kix.toml`.
    builder: Option<String>,
    /// The library's version (`kixLibrary.version`).
    version: Option<String>,
    /// The project's own files, as the library sees them
    /// (`kixLibrary.projectRoot`).
    #[serde(default)]
    project_root: Option<String>,
}

impl LibraryFacts {
    /// Return the library's version. A library that publishes none is older
    /// than the version output.
    fn library_version(&self) -> LibraryVersion {
        match self.version.as_deref() {
            Some(text) => LibraryVersion::parse(text),
            None => LibraryVersion::Older,
        }
    }
}

/// Evaluate the version of the Kix library the flake at `flake_path` uses.
/// This is the one place Kix reads it.
pub(crate) fn library_version(
    flake_path: &Path,
    input_overrides: &[(String, String)],
) -> Result<LibraryVersion, KixEvalError> {
    library_facts(flake_path, input_overrides).map(|facts| facts.library_version())
}

/// The project root the Kix library published for each project path in this
/// run, once [`library_facts`] has read it.
static PROJECT_ROOTS: Mutex<BTreeMap<PathBuf, String>> = Mutex::new(BTreeMap::new());

/// Return the paths under which a stack frame is in the project: the
/// project at `flake_path`, as given and with links resolved, and the copy
/// of it the Kix library reported. Nix names a file of the project by its
/// path in the checkout, and the library knows the copy in Kix's local store.
fn project_roots(flake_path: &Path) -> Vec<String> {
    let mut roots = vec![flake_path.to_string_lossy().into_owned()];
    if let Ok(real) = flake_path.canonicalize() {
        roots.push(real.to_string_lossy().into_owned());
    }
    roots.extend(lock(&PROJECT_ROOTS).get(flake_path).cloned());
    roots.retain(|r| r.starts_with('/'));
    roots
}

/// Return the builder the project's Kix library read from `kix.toml` and the
/// library's version, with one evaluation. Each is `None` when the flake does
/// not publish it.
fn library_facts(
    flake_path: &Path,
    input_overrides: &[(String, String)],
) -> Result<LibraryFacts, KixEvalError> {
    let body = "{ value = { builder = here.kixConfig.builder or null; version = here.kixLibrary.version or null; project_root = here.kixLibrary.projectRoot or null; }; }";
    match read_outputs::<LibraryFacts>(".", Some(flake_path), input_overrides, body) {
        Ok(Ok(facts)) => {
            if let Some(root) = &facts.project_root {
                lock(&PROJECT_ROOTS).insert(flake_path.to_path_buf(), root.clone());
            }
            Ok(facts)
        }
        Ok(Err(missing)) => match missing.other_systems() {
            Some(err) => Err(err),
            None => Ok(LibraryFacts::default()),
        },
        Err(KixEvalError::Nix(e)) => match system_eval_error(&e.stderr) {
            Some(err) => Err(err),
            None => Err(e.into()),
        },
        Err(e) => Err(e),
    }
}

/// The trace frames [`shorten_trace`] keeps, as many as Nix shows without
/// `--show-trace`.
const SHORT_TRACE_FRAMES: usize = 3;

/// Return `stderr` of a Nix evaluation cut down for a reader who did not ask
/// for `-v`.
///
/// It drops Nix's dirty-tree warning and the `trace:` lines the library
/// printed on the way. When the place nearest the error is in the project
/// (under one of `roots`), the error keeps the [`SHORT_TRACE_FRAMES`]
/// project frames nearest to it, which point at the code to change.
/// Otherwise the error was raised in the Kix library, a package, or
/// nixpkgs, whose frames rarely show a reader what to change, so Nix's
/// message stands alone. Text that is not such a trace comes back unchanged.
fn shorten_trace(stderr: &str, roots: &[String]) -> String {
    let lines: Vec<&str> = stderr
        .lines()
        .filter(|l| !l.starts_with("warning: Git tree ") && !l.starts_with("trace: "))
        .collect();
    let Some(first) = lines.iter().position(|l| l.starts_with("error:")) else {
        return stderr.to_string();
    };
    // The innermost error message follows the frames, indented under the
    // first `error:`.
    let Some(last) = lines
        .iter()
        .rposition(|l| l.starts_with(' ') && l.trim_start().starts_with("error:"))
        .filter(|&last| last > first)
    else {
        return lines.join("\n");
    };
    let indent = &lines[last][..lines[last].len() - lines[last].trim_start().len()];
    let message = &lines[last..];
    // Each frame runs from its `…` line to the next one.
    let starts: Vec<usize> = (first..last)
        .filter(|&i| lines[i].trim_start().starts_with('…'))
        .collect();
    let frames: Vec<&[&str]> = starts
        .iter()
        .enumerate()
        .map(|(n, &start)| &lines[start..starts.get(n + 1).copied().unwrap_or(last)])
        .collect();
    let location = |block: &[&str]| -> Option<String> {
        block
            .iter()
            .find_map(|l| l.trim_start().strip_prefix("at "))
            .map(str::to_string)
    };
    // The message names its own place for an error in Nix syntax, such as
    // a missing attribute. A `throw` has its place in the last frame.
    let nearest = location(message).or_else(|| frames.iter().rev().find_map(|f| location(f)));
    let in_project = |at: &str| {
        roots.iter().any(|root| {
            at.strip_prefix(root.as_str())
                .is_some_and(|rest| rest.starts_with('/'))
        })
    };
    if !nearest.as_deref().is_some_and(in_project) {
        let mut alone: Vec<String> = message
            .iter()
            .map(|l| l.strip_prefix(indent).unwrap_or(l).to_string())
            .collect();
        if !frames.is_empty() {
            alone.push(format!(
                "({} stack frame(s) hidden; run with -v to show them)",
                frames.len()
            ));
        }
        return alone.join("\n");
    }
    let kept: Vec<&[&str]> = frames
        .iter()
        .copied()
        .filter(|frame| location(frame).as_deref().is_some_and(in_project))
        .collect();
    let kept = &kept[kept.len().saturating_sub(SHORT_TRACE_FRAMES)..];
    let mut short = vec!["error:".to_string()];
    for frame in kept {
        short.extend(frame.iter().map(|l| l.to_string()));
    }
    if kept.len() < frames.len() {
        short.push(format!(
            "{indent}({} more stack frame(s) hidden; run with -v to show them)",
            frames.len() - kept.len()
        ));
        short.push(String::new());
    }
    short.extend(message.iter().map(|l| l.to_string()));
    short.join("\n")
}

fn index_path(cluster_name: &str, stdout: &str) -> Result<PathBuf, KixEvalError> {
    let index = stdout.trim();
    if !index.starts_with(super::store_path::STORE_DIR) {
        return Err(KixEvalError::StoreGraphError {
            message: format!("evaluation returned {index:?} instead of a store path"),
        });
    }

    let path = PathBuf::from(index);
    tracing::info!(
        cluster = cluster_name,
        path = %path.display(),
        "cluster activation evaluated"
    );
    Ok(path)
}

/// Return the flake attribute that holds the activation index of
/// `cluster_name` on this system.
pub(crate) fn activation_index_attr(cluster_name: &str) -> String {
    format!(
        "legacyPackages.{}.{}.{cluster_name}.activationIndex",
        current_system(),
        clusters_attr()
    )
}

/// Map every path in the closure of `root_path` that refers to other paths
/// to those paths, leaving out a path's reference to itself.
///
/// Propagates subprocess failures rather than returning an empty graph, which
/// would cause a plan to treat all live resources as orphans.
pub(crate) fn closure_graph(
    root_path: &Path,
) -> Result<HashMap<PathBuf, Vec<PathBuf>>, KixEvalError> {
    Ok(references_graph(path_info(root_path)?))
}

fn references_graph(info: Vec<(String, Vec<String>)>) -> HashMap<PathBuf, Vec<PathBuf>> {
    let mut deps = HashMap::new();
    for (path, references) in info {
        let mut refs: Vec<PathBuf> = references
            .into_iter()
            .filter(|r| *r != path)
            .map(PathBuf::from)
            .collect();
        if refs.is_empty() {
            continue;
        }
        refs.sort_by(|a, b| {
            store_name(a)
                .to_lowercase()
                .cmp(&store_name(b).to_lowercase())
        });
        deps.insert(PathBuf::from(path), refs);
    }
    deps
}

/// Query every path in the closure of `path` and its references via
/// `nix path-info --json --recursive`.
///
/// Format 1 keys the output by full store path. Nix 2.34 and later warn when
/// `--json` comes without a format and plan to refuse it.
pub fn path_info(path: &Path) -> Result<Vec<(String, Vec<String>)>, KixEvalError> {
    let out = output(
        command(Tool::Nix)?
            .args([
                "path-info",
                "--json",
                "--json-format",
                "1",
                "--recursive",
                "--extra-experimental-features",
                "nix-command",
            ])
            .arg(path),
    )?;
    let info: serde_json::Value =
        serde_json::from_slice(&out).map_err(|e| KixEvalError::Internal {
            summary: "could not read build dependency metadata",
            library: false,
            detail: format!("nix path-info printed something other than JSON: {e}"),
        })?;
    Ok(path_info_references(&info))
}

/// Extract `(path, references)` pairs from `nix path-info --json` output,
/// supporting both the object format (Nix 2.19+) and the legacy array format.
fn path_info_references(info: &serde_json::Value) -> Vec<(String, Vec<String>)> {
    let refs = |v: &serde_json::Value| -> Vec<String> {
        v.get("references")
            .and_then(|r| r.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default()
    };
    match info {
        serde_json::Value::Object(map) => map.iter().map(|(p, v)| (p.clone(), refs(v))).collect(),
        serde_json::Value::Array(items) => items
            .iter()
            .filter_map(|v| Some((v.get("path")?.as_str()?.to_string(), refs(v))))
            .collect(),
        _ => Vec::new(),
    }
}

/// Register `link` as a Nix GC root for `target` with `nix-store --add-root`.
pub(crate) fn add_gc_root(link: &Path, target: &Path) -> Result<(), NixCommandError> {
    output(
        command(Tool::NixStore)?
            .arg("--add-root")
            .arg(link)
            .arg("--realise")
            .arg(target),
    )
    .map(drop)
}

/// The commit a flake's source comes from, as `nix flake metadata` reports it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FlakeRevision {
    /// The commit `HEAD` points at.
    pub rev: String,
    /// Whether tracked files differ from `rev`. Nix leaves untracked files
    /// out of a Git flake, so they do not count.
    pub dirty: bool,
}

/// Return the commit of the Git checkout that holds the flake in
/// `flake_dir`. Return `None` for a flake outside Git or in a repository
/// with no commit.
pub fn flake_revision(flake_dir: &Path) -> Result<Option<FlakeRevision>, KixEvalError> {
    Ok(revision_of(&flake_metadata(flake_dir)?))
}

/// Return the fingerprint Nix gives the flake in `flake_dir`, or `None`
/// when Nix gives it none.
///
/// Two evaluations of the same attribute with the same fingerprint give the
/// same result. The fingerprint covers the flake's source and its
/// `flake.lock`. For a flake in a Git repository the source is the
/// repository's tracked files with their uncommitted changes, which includes
/// an input given as a relative path. For a flake in a plain folder it is
/// every file in the folder. Nix gives no fingerprint when it cannot
/// identify the source, such as a changed Git repository with submodules.
pub fn flake_fingerprint(flake_dir: &Path) -> Result<Option<String>, KixEvalError> {
    Ok(fingerprint_of(&flake_metadata(flake_dir)?))
}

/// Return what `nix flake metadata --json` prints for the flake in
/// `flake_dir`.
fn flake_metadata(flake_dir: &Path) -> Result<serde_json::Value, KixEvalError> {
    let out = output(
        command(Tool::Nix)?
            .args([
                "flake",
                "metadata",
                "--json",
                "--no-write-lock-file",
                "--extra-experimental-features",
                "nix-command flakes pipe-operators",
            ])
            .arg(flake_dir),
    )?;
    serde_json::from_slice(&out).map_err(|e| KixEvalError::Internal {
        summary: "could not read project flake metadata",
        library: false,
        detail: format!("nix flake metadata printed something other than JSON: {e}"),
    })
}

fn fingerprint_of(metadata: &serde_json::Value) -> Option<String> {
    let fingerprint = metadata.get("fingerprint")?.as_str()?;
    (!fingerprint.is_empty()).then(|| fingerprint.to_string())
}

fn revision_of(metadata: &serde_json::Value) -> Option<FlakeRevision> {
    let text = |key: &str| metadata.get(key).and_then(serde_json::Value::as_str);
    if let Some(rev) = text("revision") {
        return Some(FlakeRevision {
            rev: rev.to_string(),
            dirty: false,
        });
    }
    let rev = text("dirtyRevision")?.strip_suffix("-dirty")?;
    Some(FlakeRevision {
        rev: rev.to_string(),
        dirty: true,
    })
}

/// Return the output of `nix --version`, or `None` if `nix` cannot be run.
pub fn version() -> Option<String> {
    let out = output(command(Tool::Nix).ok()?.arg("--version")).ok()?;
    String::from_utf8(out).ok().map(|s| s.trim().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The store copy the library reported for one project shortens only
    /// that project's traces, so a run that evaluates two projects gets
    /// each one's own roots.
    #[test]
    fn each_project_keeps_its_own_store_root() {
        let a = Path::new("/projects/one-a1b2");
        let b = Path::new("/projects/two-c3d4");
        lock(&PROJECT_ROOTS).insert(a.to_path_buf(), "/nix/store/aaa-source".into());
        lock(&PROJECT_ROOTS).insert(b.to_path_buf(), "/nix/store/bbb-source".into());
        assert!(project_roots(a).contains(&"/nix/store/aaa-source".to_string()));
        assert!(!project_roots(a).contains(&"/nix/store/bbb-source".to_string()));
        assert!(project_roots(b).contains(&"/nix/store/bbb-source".to_string()));
        assert!(
            !project_roots(Path::new("/projects/three"))
                .iter()
                .any(|r| r.starts_with("/nix/store"))
        );
    }

    #[test]
    fn a_cluster_name_is_a_plain_word() {
        assert!(is_valid_cluster_name("nw1"));
        assert!(is_valid_cluster_name("homelab-kind_2"));
        for bad in ["", "../x", "a.b", "a b", "x\"; builtins.exec"] {
            assert!(!is_valid_cluster_name(bad), "{bad}");
        }
    }

    #[test]
    fn nix_string_escapes_quotes_backslashes_and_interpolation() {
        assert_eq!(nix_string("simple"), "\"simple\"");
        assert_eq!(
            nix_string("a\"b\\c${builtins.exec}\n\t"),
            "\"a\\\"b\\\\c\\${builtins.exec}\\n\\t\""
        );
    }

    fn roots() -> Vec<String> {
        vec!["/p".to_string()]
    }

    fn frame(what: &str) -> String {
        frame_at(what, "/p/f.nix")
    }

    fn frame_at(what: &str, at: &str) -> String {
        format!("       … {what}\n         at {at}:1:1:\n            1| x\n")
    }

    #[test]
    fn a_long_trace_keeps_the_frames_nearest_the_error() {
        let full = format!(
            "warning: Git tree '/p' is dirty\ntrace: [kix] warning: no DNS\nerror:\n{}\n{}\n{}\n{}\n       error: boom",
            frame("while evaluating the file"),
            frame("while evaluating the attribute 'y'"),
            frame("while evaluating the attribute 'a'"),
            frame("while calling 'h'"),
        );
        let short = shorten_trace(&full, &roots());
        assert!(
            short.starts_with("error:\n       … while evaluating the attribute 'y'"),
            "{short}"
        );
        assert!(short.contains("(1 more stack frame(s) hidden"), "{short}");
        assert!(!short.contains("while evaluating the file"), "{short}");
        assert!(!short.contains("Git tree"), "{short}");
        assert!(!short.contains("no DNS"), "{short}");
        assert!(short.contains("while calling 'h'"), "{short}");
        assert!(short.ends_with("       error: boom"), "{short}");
    }

    /// A missing attribute in a cluster file names its place in the message.
    /// The frames outside the project go.
    #[test]
    fn frames_outside_the_project_are_hidden() {
        let lib = frame_at("while calling 'mkCluster'", "/x/kix/lib/modules.nix");
        let full = format!(
            "error:\n{}\n{lib}\n       error: attribute 'b' missing\n       at /p/cluster.nix:3:5:\n            3| a.b",
            frame("while evaluating the file"),
        );
        let short = shorten_trace(&full, &roots());
        assert!(!short.contains("kix/lib"), "{short}");
        assert!(short.contains("while evaluating the file"), "{short}");
        assert!(short.contains("(1 more stack frame(s) hidden"), "{short}");
        assert!(short.ends_with("            3| a.b"), "{short}");
    }

    /// A `throw` in a package outside the project shows Nix's message alone,
    /// though the frames of the cluster definition led there.
    #[test]
    fn a_throw_outside_the_project_stands_alone() {
        let pkg = frame_at(
            "while calling 'throw'",
            "«github:kix-run/kix/abc»/kix/packages/experimental/cnpg-database/default.nix",
        );
        let full = format!(
            "error:\n{}\n{pkg}\n       error: app-db: has no `password` dependency.",
            frame("while calling anonymous lambda"),
        );
        assert_eq!(
            shorten_trace(&full, &roots()),
            "error: app-db: has no `password` dependency.\n(2 stack frame(s) hidden; run with -v to show them)"
        );
    }

    /// nixpkgs raises an unknown option, and its message names the option.
    #[test]
    fn an_unknown_option_stands_alone() {
        let full = format!(
            "error:\n{}\n{}\n       error: The option `a.b' does not exist. Definition values:\n       - In `x': 1",
            frame("while calling anonymous lambda"),
            frame_at(
                "while evaluating the module",
                "«github:NixOS/nixpkgs/abc»/lib/modules.nix"
            ),
        );
        assert_eq!(
            shorten_trace(&full, &roots()),
            "error: The option `a.b' does not exist. Definition values:\n- In `x': 1\n(2 stack frame(s) hidden; run with -v to show them)"
        );
    }

    /// A project's own folder named like a Kix folder is still the project,
    /// and a sibling folder whose name starts the same is not.
    #[test]
    fn a_frame_is_in_the_project_by_its_path() {
        let own = frame_at("while calling 'throw'", "/p/kix/packages/site/default.nix");
        let short = shorten_trace(&format!("error:\n{own}\n       error: boom"), &roots());
        assert!(short.contains("/p/kix/packages/site"), "{short}");
        let sibling = frame_at("while calling 'throw'", "/p2/default.nix");
        let short = shorten_trace(&format!("error:\n{sibling}\n       error: boom"), &roots());
        assert!(short.starts_with("error: boom\n(1 stack"), "{short}");
    }

    #[test]
    fn a_short_error_is_left_alone() {
        let text = "error: attribute 'c' missing\n       at «string»:1:24:\n       Did you mean b?";
        assert_eq!(shorten_trace(text, &roots()), text);
        assert_eq!(
            shorten_trace("not a nix error", &roots()),
            "not a nix error"
        );
    }

    /// An error from `kix.fail` comes back as its fields, without the trace.
    #[test]
    fn a_library_error_is_read_from_its_fields() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("flake.nix"),
            r#"{
              outputs = _: let c.kixClusters.c.activationIndex = throw ''
                [K0001] app/web: replicas was removed.
                kix-error/1 {"errors":[{"id":"K0001","instance":"app/web","message":"replicas was removed.","fix":"Set \"replicas\"."}]}''; in {
                legacyPackages = { x86_64-linux = c; aarch64-linux = c; x86_64-darwin = c; aarch64-darwin = c; };
              };
            }"#,
        )
        .unwrap();
        let err = eval_activation_index(dir.path(), "c", &[], &|_| {}).unwrap_err();
        let KixEvalError::Library(errors) = &err else {
            panic!("{err}");
        };
        assert_eq!(errors.errors[0].id.as_deref(), Some("K0001"));
        assert_eq!(
            err.to_string(),
            "[K0001] app/web: replicas was removed.\nFix: Set \"replicas\"."
        );
    }

    use serde_json::json;

    #[test]
    fn a_graph_query_that_fails_is_an_error() {
        let dir = tempfile::tempdir().unwrap();
        let err = closure_graph(dir.path()).unwrap_err();
        assert!(err.to_string().contains("nix path-info"), "{err}");
    }

    /// Only paths with references other than themselves get an entry, and
    /// each list is in name order.
    #[test]
    fn the_graph_leaves_out_self_references() {
        let p = |s: &str| format!("/nix/store/{:0>32}-{s}", s.len());
        let graph = references_graph(vec![
            (p("a"), vec![p("a"), p("zz"), p("bbb")]),
            (p("bbb"), vec![p("bbb")]),
            (p("zz"), vec![]),
        ]);
        assert_eq!(
            graph,
            HashMap::from([(PathBuf::from(p("a")), vec![p("bbb").into(), p("zz").into()])])
        );
    }

    #[test]
    fn a_failure_names_the_command_its_status_and_stderr() {
        let dir = tempfile::tempdir().unwrap();
        let err = output(
            Command::new("sh")
                .args(["-c", "echo out; echo broke >&2; exit 3"])
                .current_dir(dir.path()),
        )
        .unwrap_err();
        assert_eq!(
            err.to_string(),
            format!(
                "`sh -c 'echo out; echo broke >&2; exit 3'` in {} failed (exit status: 3): broke",
                dir.path().display()
            )
        );

        let err = output(&mut Command::new("/nonexistent/nix")).unwrap_err();
        assert!(
            err.to_string()
                .starts_with("`/nonexistent/nix` did not run: "),
            "{err}"
        );
    }

    /// The command line pastes into a shell as it ran.
    #[test]
    fn an_argument_a_shell_would_split_is_quoted() {
        let mut cmd = Command::new("nix");
        cmd.args(["build", ".#c", "git+https://h/r?ref=a&rev=b", "it's", ""]);
        assert_eq!(
            NixCommandError::new(&cmd, None, String::new()).command,
            r"nix build .#c 'git+https://h/r?ref=a&rev=b' 'it'\''s' ''"
        );
    }

    /// A cluster whose evaluation fails is not reported as missing, though
    /// Nix's stack trace says "attribute" and the error says "missing".
    #[test]
    fn an_evaluation_error_is_not_a_missing_cluster() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("flake.nix"),
            r#"{
              outputs = _: let c.kixClusters.c.activationIndex = throw "attribute 'root' missing"; in {
                legacyPackages = { x86_64-linux = c; aarch64-linux = c; x86_64-darwin = c; aarch64-darwin = c; };
              };
            }"#,
        )
        .unwrap();
        let build = |cluster| eval_activation_index(dir.path(), cluster, &[], &|_| {});
        let err = build("c").unwrap_err();
        assert!(matches!(err, KixEvalError::Nix(_)), "{err}");
        assert!(
            err.to_string().contains("attribute 'root' missing"),
            "{err}"
        );
        assert!(matches!(
            build("other").unwrap_err(),
            KixEvalError::ClusterNotFound { .. }
        ));
    }

    /// A cluster that stops at a Nix type error reports that error. Nix
    /// reports an attribute path through such a cluster as an attribute the
    /// flake does not provide.
    #[test]
    fn a_type_error_in_a_cluster_is_reported_as_itself() {
        let dir = tempfile::tempdir().unwrap();
        let system = current_system();
        std::fs::write(
            dir.path().join("flake.nix"),
            format!(
                "{{ outputs = _: {{ legacyPackages.{system}.kixClusters.c = builtins.seq (builtins.length 1) {{ activationIndex = \"x\"; }}; }}; }}"
            ),
        )
        .unwrap();
        let err = eval_activation_index(dir.path(), "c", &[], &|_| {}).unwrap_err();
        assert!(matches!(err, KixEvalError::Nix(_)), "{err}");
        assert!(
            err.to_string()
                .contains("expected a list but found an integer"),
            "{err}"
        );
    }

    /// A remote flake reference is part of the installable.
    #[test]
    fn every_output_of_a_remote_flake_is_an_installable() {
        assert_eq!(all_outputs("github:org/repo"), "github:org/repo#.");
        assert_eq!(all_outputs("."), ".#.");
    }

    #[test]
    fn an_answer_is_a_value_or_what_is_missing() {
        assert_eq!(parse_answer::<u8>(br#"{"value":1}"#), Ok(Ok(1)));
        assert_eq!(
            parse_answer::<u8>(br#"{"missing":"system","provided":["a"]}"#),
            Ok(Err(Missing::System {
                provided: vec!["a".into()]
            }))
        );
        assert_eq!(
            parse_answer::<u8>(br#"{"missing":"cluster"}"#),
            Ok(Err(Missing::Cluster))
        );
        assert!(parse_answer::<u8>(br#"{"missing":"moon"}"#).is_err());
        assert!(parse_answer::<u8>(b"{}").is_err());
    }

    /// A flake that provides its outputs for other systems only is reported
    /// as such, naming this system and the systems it has, not as a missing
    /// cluster.
    #[test]
    fn a_flake_for_other_systems_names_them() {
        let dir = tempfile::tempdir().unwrap();
        let other = other_system();
        std::fs::write(
            dir.path().join("flake.nix"),
            format!(
                "{{ outputs = _: {{ legacyPackages.{other}.kixClusters.c.activationIndex = null; }}; }}"
            ),
        )
        .unwrap();
        let err = eval_activation_index(dir.path(), "c", &[], &|_| {}).unwrap_err();
        match &err {
            KixEvalError::SystemNotProvided { system, provided } => {
                assert_eq!(system, current_system());
                assert_eq!(provided, &[other.to_string()]);
            }
            e => panic!("{e}"),
        }
        let msg = err.to_string();
        assert!(
            msg.contains(&format!(
                "systems = [ \"{other}\" \"{}\" ]",
                current_system()
            )),
            "{msg}"
        );
    }

    /// A flake that provides no `legacyPackages` at all says nothing about
    /// systems, so a missing cluster is still a missing cluster.
    #[test]
    fn a_flake_with_no_packages_has_no_system_to_blame() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("flake.nix"), "{ outputs = _: { }; }").unwrap();
        assert!(matches!(
            eval_activation_index(dir.path(), "c", &[], &|_| {}).unwrap_err(),
            KixEvalError::ClusterNotFound { .. }
        ));
    }

    /// A cluster without an activation index is a bug in the library, not
    /// a missing cluster.
    #[test]
    fn a_cluster_without_an_index_is_a_library_bug() {
        let dir = tempfile::tempdir().unwrap();
        let system = current_system();
        std::fs::write(
            dir.path().join("flake.nix"),
            format!("{{ outputs = _: {{ legacyPackages.{system}.kixClusters.c = {{ }}; }}; }}"),
        )
        .unwrap();
        let err = eval_activation_index(dir.path(), "c", &[], &|_| {}).unwrap_err();
        assert!(
            matches!(err, KixEvalError::Internal { library: true, .. }),
            "{err}"
        );
        assert!(matches!(
            eval_activation_index(dir.path(), "other", &[], &|_| {}).unwrap_err(),
            KixEvalError::ClusterNotFound { .. }
        ));
    }

    #[test]
    fn a_flake_revision_is_clean_dirty_or_absent() {
        let rev = "0b88f978a1ed669ea9f12b63605c8101d2f48fcd";
        assert_eq!(
            revision_of(&json!({"revision": rev, "dirtyRevision": null})),
            Some(FlakeRevision {
                rev: rev.into(),
                dirty: false
            })
        );
        assert_eq!(
            revision_of(&json!({"revision": null, "dirtyRevision": format!("{rev}-dirty")})),
            Some(FlakeRevision {
                rev: rev.into(),
                dirty: true
            })
        );
        // A path flake, or a repository with no commit.
        assert_eq!(revision_of(&json!({"url": "path:/x"})), None);
        assert_eq!(
            revision_of(&json!({"revision": null, "dirtyRevision": null})),
            None
        );
    }

    #[test]
    fn path_info_in_either_shape() {
        let refs = vec!["/nix/store/b".to_string()];
        let new = json!({"/nix/store/a": {"references": ["/nix/store/b"]}});
        let old = json!([{"path": "/nix/store/a", "references": ["/nix/store/b"]}]);
        for info in [new, old] {
            assert_eq!(
                path_info_references(&info),
                vec![("/nix/store/a".to_string(), refs.clone())]
            );
        }
    }

    #[test]
    fn eval_instance_out_reads_summary_fields_parts_and_errors() {
        let dir = tempfile::tempdir().unwrap();
        let system = current_system();
        std::fs::write(
            dir.path().join("flake.nix"),
            format!(
                r#"{{
  outputs = _: {{
    legacyPackages.{system}.kixClusters.demo.instances = {{
      "kube-system".karpenter = {{
        raw = {{ deployment = {{}}; service = {{}}; root = {{}}; }};
        out = {{
          name = "karpenter";
          port = 8080;
          iamPolicies = {{
            controller = {{ Version = "2012-10-17"; }};
          }};
          mkRule = x: x;
          helpers = {{ build = x: x; }};
        }};
      }};
      apps.web = {{ raw = {{}}; out = {{ name = "apps-web"; }}; }};
      staging.web = {{ raw = {{}}; out = {{ name = "staging-web"; }}; }};
    }};
  }};
}}"#
            ),
        )
        .unwrap();

        // Summary by unqualified name.
        let summary =
            eval_instance_out(dir.path(), "demo", "karpenter", None, false, &[], &|_| {}).unwrap();
        match summary {
            InstanceOut::Summary {
                namespace,
                instance,
                attributes,
            } => {
                assert_eq!(namespace, "kube-system");
                assert_eq!(instance, "karpenter");
                assert_eq!(
                    attributes.get("name"),
                    Some(&OutEntry::String {
                        value: "karpenter".into()
                    })
                );
                assert_eq!(attributes.get("port"), Some(&OutEntry::Int { value: 8080 }));
                assert_eq!(attributes.get("mkRule"), Some(&OutEntry::Function));
                assert_eq!(
                    attributes.get("iamPolicies"),
                    Some(&OutEntry::Set {
                        keys: vec!["controller".into()]
                    })
                );
            }
            other => panic!("unexpected summary: {other:?}"),
        }

        // Nested field value.
        let iam = eval_instance_out(
            dir.path(),
            "demo",
            "kube-system/karpenter",
            Some(&["iamPolicies", "controller"]),
            false,
            &[],
            &|_| {},
        )
        .unwrap();
        assert_eq!(
            iam,
            InstanceOut::Value {
                namespace: "kube-system".into(),
                instance: "karpenter".into(),
                value: json!({ "Version": "2012-10-17" }),
            }
        );

        // Parts list.
        let parts =
            eval_instance_out(dir.path(), "demo", "karpenter", None, true, &[], &|_| {}).unwrap();
        assert_eq!(
            parts,
            InstanceOut::Parts {
                namespace: "kube-system".into(),
                instance: "karpenter".into(),
                parts: vec!["deployment".into(), "root".into(), "service".into()],
            }
        );

        // Ambiguous unqualified name vs qualified name.
        let ambig =
            eval_instance_out(dir.path(), "demo", "web", None, false, &[], &|_| {}).unwrap();
        assert_eq!(
            ambig,
            InstanceOut::InstanceAmbiguous {
                matches: vec!["apps/web".into(), "staging/web".into()],
            }
        );
        let qual = eval_instance_out(
            dir.path(),
            "demo",
            "apps/web",
            Some(&["name"]),
            false,
            &[],
            &|_| {},
        )
        .unwrap();
        assert_eq!(
            qual,
            InstanceOut::Value {
                namespace: "apps".into(),
                instance: "web".into(),
                value: json!("apps-web"),
            }
        );

        // Function and set-containing-functions errors.
        let fn_err = eval_instance_out(
            dir.path(),
            "demo",
            "karpenter",
            Some(&["mkRule"]),
            false,
            &[],
            &|_| {},
        )
        .unwrap();
        assert!(matches!(fn_err, InstanceOut::FieldIsFunction { .. }));

        let set_fn_err = eval_instance_out(
            dir.path(),
            "demo",
            "karpenter",
            Some(&["helpers"]),
            false,
            &[],
            &|_| {},
        )
        .unwrap();
        assert_eq!(
            set_fn_err,
            InstanceOut::FieldContainsFunctions {
                namespace: "kube-system".into(),
                instance: "karpenter".into(),
                keys: vec!["build".into()],
            }
        );

        // Missing field and missing instance.
        let missing_field = eval_instance_out(
            dir.path(),
            "demo",
            "karpenter",
            Some(&["nope"]),
            false,
            &[],
            &|_| {},
        )
        .unwrap();
        assert!(matches!(
            missing_field,
            InstanceOut::FieldNotFound { segment, .. } if segment == "nope"
        ));

        let missing_inst =
            eval_instance_out(dir.path(), "demo", "ghost", None, false, &[], &|_| {}).unwrap();
        assert!(matches!(missing_inst, InstanceOut::InstanceNotFound { .. }));
    }
}
