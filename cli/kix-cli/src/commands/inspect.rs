//! `kix inspect`: show what a plan file or a bundle holds, and check it.
//!
//! The command reads the header's `format` to tell the two kinds apart,
//! then reads the file with that kind's own reader (`kix::plan::file` or
//! `kix_bundle`), which applies its own caps and checks. Every mode checks
//! the whole file first. Only the summary prints anything of a file that
//! fails, so that a failed check is never hidden behind its contents.
//!
//! The summary's JSON is a stable interface, described by
//! `schema/inspect.schema.json`. Set [`SCHEMA_VERSION`] to the day's date
//! when a change to it is not backward compatible.

use std::fs::{self, File, OpenOptions};
use std::io::{BufReader, Write};
use std::path::{Component, Path};

use kix::plan::document::{MadeBy, Plan, Summary};
use kix::plan::file::{PlanFile, Rollout};
use kix::text::printable;
use kix_bundle::{Bundle, OpenBundle};
use kix_container::{ContainerError, Files};
use miette::{Result, miette};
use serde::Serialize;
use serde_json::Value;

use crate::cli::{InspectArgs, InspectPart};
use crate::exit::Exit;
use crate::output::{self, CommandResponse};

/// The date of the summary's last change that was not backward compatible.
pub const SCHEMA_VERSION: &str = "2026-12-05";

/// The kind of file, from its header's `format`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, schemars::JsonSchema)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Kind {
    /// A plan file (`.kixplan`), from `kix plan --out` or `kix diff --out`.
    Plan,
    /// A bundle (`.kixbundle`), from `kix bundle`.
    Bundle,
}

/// What `kix inspect FILE` prints: what the file holds, and whether every
/// file inside it passes its check.
#[derive(Serialize, schemars::JsonSchema)]
pub(crate) struct InspectResponse {
    /// The date, `YYYY-MM-DD`, of this document's last change that was not
    /// backward compatible.
    schema_version: String,
    kind: Kind,
    /// The file, as the command line names it.
    path: String,
    /// The header's `format`: `kixplan` or `kix-bundle`.
    format: String,
    /// The header's format version.
    version: u32,
    /// The size of the file.
    stored_bytes: u64,
    /// How many files the header lists.
    files: usize,
    /// The size of the files the header lists, uncompressed.
    content_bytes: u64,
    check: Check,
    /// Present when `kind` is `plan`.
    #[serde(skip_serializing_if = "Option::is_none")]
    plan: Option<PlanSummary>,
    /// Present when `kind` is `bundle`.
    #[serde(skip_serializing_if = "Option::is_none")]
    bundle: Option<BundleSummary>,
}

/// The result of reading every byte of the file and checking each file
/// inside it. A plan file checks each manifest against its SHA-256. A
/// bundle checks each file against its store path, and that the files make
/// a valid build.
#[derive(Serialize, schemars::JsonSchema)]
struct Check {
    passed: bool,
    /// The SHA-256 of the whole file, lowercase hex. `null` when the check
    /// failed.
    sha256: Option<String>,
    /// Why the check failed. `null` when it passed.
    error: Option<String>,
}

/// What a plan file holds.
#[derive(Serialize, schemars::JsonSchema)]
struct PlanSummary {
    /// The Kix cluster the plan is for.
    cluster: String,
    made_by: MadeBy,
    /// The version of Kix that made the plan.
    kix_version: String,
    /// How many packages the plan adds, removes, changes, and leaves alone.
    packages: Summary,
    /// How many objects the planned deploy writes and deletes. `null` for a
    /// plan from `kix diff`, which plans no deploy.
    objects: Option<ObjectCounts>,
    /// How many objects the file holds manifests of: those the plan adds,
    /// changes, or removes.
    shown: usize,
}

#[derive(Serialize, schemars::JsonSchema)]
struct ObjectCounts {
    writes: usize,
    deletes: usize,
}

/// What a bundle holds.
#[derive(Serialize, schemars::JsonSchema)]
struct BundleSummary {
    /// The Kix cluster of the build, from its Activation record. `null` when
    /// the check failed.
    cluster: Option<String>,
    /// The Kix that wrote the bundle.
    kix_rev: String,
    /// Whether the bundle holds an account of the build's source.
    receipt: bool,
    /// How many warnings of the Kix library the bundle holds.
    warnings: usize,
    /// The objects of the build. `null` when the check failed.
    objects: Option<usize>,
    /// The package instances of the build. `null` when the check failed.
    packages: Option<Vec<BundlePackage>>,
}

#[derive(Serialize, schemars::JsonSchema)]
struct BundlePackage {
    /// `namespace/instance`.
    key: String,
    version: Option<String>,
}

/// What `kix inspect FILE --object ID` prints.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub(crate) enum ObjectResponse {
    /// An object a plan file shows.
    Plan {
        id: String,
        /// The package the plan lists the object under: `namespace/instance`,
        /// or `_cluster` for an object outside any package.
        package: String,
        /// `null` when the deploy does not replace the object's Pods.
        rollout: Option<Rollout>,
        /// The deployed or live object. `null` when the deploy creates it.
        old: Option<Value>,
        /// The object after the deploy. `null` when the deploy deletes it.
        new: Option<Value>,
    },
    /// An object of the build a bundle holds.
    Bundle {
        id: String,
        /// The package that owns the object: `namespace/instance`, or
        /// `_cluster` for an object outside any package.
        package: String,
        manifest: Value,
    },
}

/// One part of the file, printed as JSON or YAML.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(transparent)]
pub(crate) struct Section(Value);

impl CommandResponse for Section {
    fn text(&self) -> String {
        serde_json::to_string_pretty(&self.0).unwrap_or_default()
    }
}

impl CommandResponse for ObjectResponse {
    fn text(&self) -> String {
        serde_json::to_string_pretty(self).unwrap_or_default()
    }
}

/// Run `kix inspect`.
pub fn run(args: &InspectArgs) -> Result<Exit> {
    let path = &args.file;
    let kind = kind_of(path)?;
    if args.part.is_summary() {
        let response = summary(kind, path)?;
        output::result(&response)?;
        return Ok(Exit::failure_if(!response.check.passed));
    }
    match kind {
        Kind::Plan => plan(path, &args.part),
        Kind::Bundle => bundle(path, &args.part),
    }
}

/// Return the summary of the file at `path`. A file that fails its check
/// still gets a summary of what its header says, when the header reads.
fn summary(kind: Kind, path: &Path) -> Result<InspectResponse> {
    match kind {
        Kind::Plan => {
            let (header, check) = match PlanFile::verify(open(path)?) {
                Ok((file, sha256)) => (file.into_header(), Check::passed(sha256)),
                Err(e) => {
                    let file = PlanFile::open(open(path)?)
                        .map_err(|_| miette!("cannot read {}: {e}", path.display()))?;
                    (file.into_header(), Check::failed(&e))
                }
            };
            let mut response = InspectResponse::new(
                Kind::Plan,
                path,
                (&header.format, header.version),
                header.files.iter().map(|f| f.size),
                check,
            )?;
            response.plan = Some(plan_summary(&header.plan, header.shown.len()));
            Ok(response)
        }
        Kind::Bundle => {
            let checked = Bundle::read(open(path)?);
            let (header, check, built) = match &checked {
                Ok((bundle, graph)) => (
                    bundle.header().clone(),
                    Check::passed(bundle.sha256().to_string()),
                    Some((bundle.cluster(), graph)),
                ),
                Err(e) => {
                    let open = OpenBundle::open(open(path)?)
                        .map_err(|_| miette!("cannot read {}: {e}", path.display()))?;
                    (open.header().clone(), Check::failed(e), None)
                }
            };
            let mut response = InspectResponse::new(
                Kind::Bundle,
                path,
                (&header.format, header.version),
                header.files.iter().map(|f| f.size),
                check,
            )?;
            response.bundle = Some(BundleSummary {
                cluster: built.map(|(cluster, _)| cluster.to_string()),
                kix_rev: header.kix_rev.clone(),
                receipt: header.receipt.is_some(),
                warnings: header.warnings.len(),
                objects: built.map(|(_, graph)| graph.resources.len()),
                packages: built.map(|(_, graph)| {
                    graph
                        .packages
                        .values()
                        .map(|p| BundlePackage {
                            key: format!("{}/{}", p.namespace, p.instance_name),
                            version: p.version.clone(),
                        })
                        .collect()
                }),
            });
            Ok(response)
        }
    }
}

fn open(path: &Path) -> Result<BufReader<File>> {
    File::open(path).map(BufReader::new).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            // Before Kix 0.10, `kix inspect CLUSTER` listed a cluster's
            // resources.
            miette!(
                help = "Check the file path (`kix inspect` reads a `.kixplan` or `.kixbundle` file). To list a cluster's resources, run `kix list resources CLUSTER`. [K0450]",
                "cannot read {}: {e}",
                path.display()
            )
        } else {
            miette!("cannot read {}: {e}", path.display())
        }
    })
}

/// Read the header's `format` under the widest caps of the two kinds. The
/// kind's own reader then applies its own caps.
fn kind_of(path: &Path) -> Result<Kind> {
    let widest = kix::plan::file::LIMITS.widest(kix_bundle::LIMITS);
    let found = kix_container::format_of(&mut open(path)?, &widest).map_err(|e| match e {
        ContainerError::NotSeekable => miette!(
            "{} is not a plan file or a bundle (or the file is truncated). Pass a `.kixplan` file from `kix plan --out` or `kix diff --out`, or a `.kixbundle` file from `kix bundle`.",
            path.display()
        ),
        e => miette!(
            "cannot read {}: {}",
            path.display(),
            printable(&e.to_string())
        ),
    })?;
    if found.format == kix::plan::file::FORMAT {
        Ok(Kind::Plan)
    } else if found.format == kix_bundle::FORMAT {
        Ok(Kind::Bundle)
    } else {
        Err(miette!(
            "{} has format '{}', which `kix inspect` cannot read. Pass a plan file (`.kixplan`, format '{}') or a bundle (`.kixbundle`, format '{}').",
            path.display(),
            printable(&found.format),
            kix::plan::file::FORMAT,
            kix_bundle::FORMAT
        ))
    }
}

fn plan(path: &Path, part: &InspectPart) -> Result<Exit> {
    let checked = PlanFile::verify(open(path)?);
    let (mut file, _) = checked.map_err(|e| failed(path, &e))?;
    if let Some(dir) = &part.unpack {
        let header = file.header().clone();
        return unpack(dir, &header, &mut file);
    }
    let header = file.header();
    if part.plan {
        return section(&header.plan);
    }
    if part.graph {
        return section(&header.graph);
    }
    if let Some(id) = &part.object {
        let Some(shown) = header.shown.get(id).cloned() else {
            let ids: Vec<&str> = header.shown.keys().map(String::as_str).collect();
            return Err(miette!(
                "plan file {} has no manifests for '{}'. Plan files store manifests only for added, changed, or removed objects: {}. Pass one of those IDs to `--object`, or pass `--graph` to list every object in the build.",
                path.display(),
                printable(id),
                printable(&ids.join(", "))
            ));
        };
        let old = file.old_manifest(id).map_err(|e| failed(path, &e))?;
        let new = file.new_manifest(id).map_err(|e| failed(path, &e))?;
        output::result(&ObjectResponse::Plan {
            id: id.clone(),
            package: shown.package,
            rollout: shown.rollout,
            old,
            new,
        })?;
        return Ok(Exit::Success);
    }
    Err(not_in_kind(Kind::Plan, part))
}

fn bundle(path: &Path, part: &InspectPart) -> Result<Exit> {
    let checked = Bundle::read(open(path)?);
    let (mut bundle, graph) = checked.map_err(|e| failed(path, &e))?;
    if let Some(dir) = &part.unpack {
        let header = bundle.header().clone();
        let open: &mut OpenBundle<_> = &mut bundle;
        return unpack(dir, &header, open);
    }
    if part.graph {
        let listing = kix::plan::file::graph_of(&graph).map_err(|e| miette!("{e}"))?;
        return section(&listing);
    }
    if part.receipt {
        return section(&bundle.header().receipt);
    }
    if part.warnings {
        return section(&bundle.header().warnings);
    }
    if let Some(id) = &part.object {
        let found = graph.resources.values().find(|r| {
            kix::manifest::types::ResourceId::from_value(&r.manifest).display_id() == *id
        });
        let Some(resource) = found else {
            return Err(miette!(
                "bundle {} contains no object '{}'. Run `kix inspect {} --graph` to list every object ID in this bundle (such as `Deployment.apps/web@shop`).",
                path.display(),
                printable(id),
                path.display()
            ));
        };
        let package = graph
            .resource_owner
            .get(&resource.store_path)
            .and_then(|owner| graph.packages.get(owner))
            .map_or_else(
                || "_cluster".to_string(),
                |p| format!("{}/{}", p.namespace, p.instance_name),
            );
        output::result(&ObjectResponse::Bundle {
            id: id.clone(),
            package,
            manifest: resource.manifest.clone(),
        })?;
        return Ok(Exit::Success);
    }
    Err(not_in_kind(Kind::Bundle, part))
}

/// Return the error for a flag that asks for a part this kind of file does
/// not have.
fn not_in_kind(kind: Kind, part: &InspectPart) -> miette::Report {
    let (flag, has, other) = match kind {
        Kind::Plan => (
            if part.receipt {
                "--receipt"
            } else {
                "--warnings"
            },
            "--plan, --graph, --object, or --unpack",
            "a bundle",
        ),
        Kind::Bundle => (
            "--plan",
            "--graph, --receipt, --warnings, --object, or --unpack",
            "a plan file",
        ),
    };
    let this = match kind {
        Kind::Plan => "a plan file",
        Kind::Bundle => "a bundle",
    };
    miette!(
        "{flag} is only for {other}, and this file is {this}. For {this}, pass {has} (or no flag to print the summary)."
    )
}

/// Return the error for a file whose check failed, in a mode that prints
/// nothing of a file that fails.
fn failed(path: &Path, e: &impl std::fmt::Display) -> miette::Report {
    miette!(
        "{} failed its integrity check: {e}\nKix did not print or unpack its contents. Run `kix inspect {}` without flags to view the summary from its header, or re-create the file.",
        path.display(),
        path.display()
    )
}

impl InspectResponse {
    /// Return the summary of the file at `path` without the part that
    /// depends on its kind. `sizes` are the sizes the header lists.
    fn new(
        kind: Kind,
        path: &Path,
        (format, version): (&str, u32),
        sizes: impl Iterator<Item = u64>,
        check: Check,
    ) -> Result<InspectResponse> {
        let stored_bytes = fs::metadata(path)
            .map(|m| m.len())
            .map_err(|e| miette!("cannot read {}: {e}", path.display()))?;
        let (files, content_bytes) = sizes.fold((0, 0), |(n, sum), size| {
            (n + 1, u64::saturating_add(sum, size))
        });
        Ok(InspectResponse {
            schema_version: SCHEMA_VERSION.to_string(),
            kind,
            path: path.display().to_string(),
            format: format.to_string(),
            version,
            stored_bytes,
            files,
            content_bytes,
            check,
            plan: None,
            bundle: None,
        })
    }
}

fn section(value: &impl Serialize) -> Result<Exit> {
    let value = serde_json::to_value(value).map_err(|e| miette!("{e}"))?;
    output::result(&Section(value))?;
    Ok(Exit::Success)
}

impl Check {
    fn passed(sha256: String) -> Check {
        Check {
            passed: true,
            sha256: Some(sha256),
            error: None,
        }
    }

    fn failed(e: &impl std::fmt::Display) -> Check {
        Check {
            passed: false,
            sha256: None,
            error: Some(e.to_string()),
        }
    }
}

fn plan_summary(plan: &Plan, shown: usize) -> PlanSummary {
    PlanSummary {
        cluster: plan.cluster.clone(),
        made_by: plan.made_by,
        kix_version: plan.kix.version.clone(),
        packages: plan.packages.summary.clone(),
        objects: plan.objects.as_ref().map(|o| ObjectCounts {
            writes: o.writes.len(),
            deletes: o.deletes.len(),
        }),
        shown,
    }
}

impl CommandResponse for InspectResponse {
    fn text(&self) -> String {
        let mut rows: Vec<(&str, String)> = vec![(
            "Format",
            format!("{} version {}", printable(&self.format), self.version),
        )];
        if let Some(plan) = &self.plan {
            let made_by = match plan.made_by {
                MadeBy::DryRun => "server-side dry run",
                MadeBy::LiveRead => "read-only cluster or snapshot comparison",
                MadeBy::Builds => "build-to-build comparison",
            };
            let p = &plan.packages;
            rows.extend([
                ("Cluster", printable(&plan.cluster)),
                (
                    "Made by",
                    format!("{made_by}, Kix {}", printable(&plan.kix_version)),
                ),
                (
                    "Packages",
                    format!(
                        "{} added, {} removed, {} changed, {} unchanged",
                        p.added, p.removed, p.changed, p.unchanged
                    ),
                ),
            ]);
            if let Some(o) = &plan.objects {
                rows.push((
                    "Objects",
                    format!("{} to write, {} to delete", o.writes, o.deletes),
                ));
            }
            rows.push((
                "Shown",
                format!("{} objects with saved manifests", plan.shown),
            ));
        }
        if let Some(bundle) = &self.bundle {
            let unknown = || "unknown (check failed)".to_string();
            rows.extend([
                (
                    "Cluster",
                    bundle.cluster.as_deref().map_or_else(unknown, printable),
                ),
                ("Made by", format!("Kix {}", printable(&bundle.kix_rev))),
                (
                    "Receipt",
                    if bundle.receipt { "yes" } else { "none" }.to_string(),
                ),
                ("Warnings", bundle.warnings.to_string()),
                (
                    "Objects",
                    bundle.objects.map_or_else(unknown, |n| n.to_string()),
                ),
            ]);
            match &bundle.packages {
                Some(packages) => {
                    let mut list = packages.len().to_string();
                    for p in packages {
                        list.push_str(&format!("\n    {}", printable(&p.key)));
                        if let Some(v) = &p.version {
                            list.push_str(&format!(" {}", printable(v)));
                        }
                    }
                    rows.push(("Packages", list));
                }
                None => rows.push(("Packages", unknown())),
            }
        }
        rows.push((
            "Files",
            format!(
                "{} ({} bytes uncompressed, {} bytes compressed)",
                self.files, self.content_bytes, self.stored_bytes
            ),
        ));
        let check = match (&self.check.sha256, &self.check.error) {
            (Some(sha256), _) => format!(
                "{} ({})\n  SHA-256:   {sha256}",
                output::green("passed"),
                match self.kind {
                    Kind::Plan => "every manifest is valid JSON and matches its SHA-256 digest",
                    Kind::Bundle => {
                        "every file matches its content-addressed store path and forms a valid build"
                    }
                }
            ),
            (None, error) => format!(
                "{}: {}",
                output::red("FAILED"),
                error.as_deref().unwrap_or_default()
            ),
        };
        rows.push(("Check", check));
        let title = match self.kind {
            Kind::Plan => "Plan file",
            Kind::Bundle => "Bundle",
        };
        let mut text = format!("{} {}\n", output::bold(title), self.path);
        for (label, value) in rows {
            text.push_str(&format!("  {:<10} {value}\n", format!("{label}:")));
        }
        text
    }
}

/// Write the header to `DIR/header.json` and each file to
/// `DIR/files/<name>`. Every name must be one path component, and no file
/// is overwritten.
fn unpack<F: Files>(dir: &Path, header: &impl Serialize, files: &mut F) -> Result<Exit>
where
    F::Error: std::fmt::Display,
{
    if let Some(bad) = (0..files.count())
        .map(|i| files.name(i))
        .find(|name| !is_one_component(name))
    {
        return Err(miette!(
            "cannot unpack entry '{}': it is not a plain file name (entry names cannot be empty, `.`, or `..`, or contain path separators). Nothing was written.",
            printable(bad)
        ));
    }
    prepare(dir)?;
    let header = serde_json::to_vec_pretty(header).map_err(|e| miette!("{e}"))?;
    write_new(&dir.join("header.json"), &header)?;
    let folder = dir.join("files");
    fs::create_dir(&folder).map_err(|e| miette!("cannot create {}: {e}", folder.display()))?;
    for i in 0..files.count() {
        let bytes = files.read_file(i).map_err(|e| miette!("{e}"))?;
        write_new(&folder.join(files.name(i)), &bytes)?;
    }
    crate::say!(
        "Wrote header.json and {} files to {}",
        files.count(),
        dir.display()
    );
    Ok(Exit::Success)
}

/// Return whether `name` is one normal path component: not empty, `.`, or
/// `..`, and without a separator.
fn is_one_component(name: &str) -> bool {
    let mut parts = Path::new(name).components();
    matches!(
        (parts.next(), parts.next()),
        (Some(Component::Normal(part)), None) if part == name
    ) && !name.contains(['/', '\\', '\0'])
}

/// Create `dir`, or check that it is an empty folder.
fn prepare(dir: &Path) -> Result<()> {
    match fs::metadata(dir) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            fs::create_dir_all(dir).map_err(|e| miette!("cannot create {}: {e}", dir.display()))
        }
        Err(e) => Err(miette!("cannot read {}: {e}", dir.display())),
        Ok(meta) if !meta.is_dir() => Err(miette!(
            "cannot unpack into {}: that path exists and is a file. Nothing was written. Pass `--unpack` a new or empty directory.",
            dir.display()
        )),
        Ok(_) => {
            let mut entries =
                fs::read_dir(dir).map_err(|e| miette!("cannot read {}: {e}", dir.display()))?;
            if entries.next().is_some() {
                return Err(miette!(
                    "cannot unpack into {}: directory is not empty, and `kix inspect --unpack` never overwrites existing files. Nothing was written. Pass `--unpack` a new or empty directory.",
                    dir.display()
                ));
            }
            Ok(())
        }
    }
}

/// Write `bytes` to a new file at `path`. Fails when anything, including a
/// symbolic link, is already there.
fn write_new(path: &Path, bytes: &[u8]) -> Result<()> {
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)
        .and_then(|mut f| f.write_all(bytes))
        .map_err(|e| miette!("cannot write {}: {e}", path.display()))
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use serde_json::json;

    use super::*;

    fn fixture(relative: &str) -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("..")
            .join(relative)
    }

    fn plan_fixture() -> PathBuf {
        fixture("kix/tests/fixtures/plan.kixplan")
    }

    fn bundle_fixture() -> PathBuf {
        fixture("kix-bundle/tests/fixtures/kix-enterprise-test.kixbundle")
    }

    /// Return the committed schema `file` of `schema/`.
    fn schema(file: &str) -> Value {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("schema")
            .join(file);
        serde_json::from_str(&fs::read_to_string(path).unwrap()).unwrap()
    }

    /// Check `value` against `node` of the schema `root`, for the keywords
    /// schemars writes. Every key of an object must be among the schema's
    /// properties, so a field the type adds without a schema fails too.
    fn validate(root: &Value, node: &Value, value: &Value, at: &str, errors: &mut Vec<String>) {
        if node == &json!(true) {
            return;
        }
        if let Some(reference) = node["$ref"].as_str() {
            let name = reference.trim_start_matches("#/$defs/");
            return validate(root, &root["$defs"][name], value, at, errors);
        }
        for keyword in ["oneOf", "anyOf"] {
            if let Some(variants) = node[keyword].as_array() {
                let fits = variants
                    .iter()
                    .filter(|v| {
                        let mut e = Vec::new();
                        validate(root, v, value, at, &mut e);
                        e.is_empty()
                    })
                    .count();
                if fits == 0 || (keyword == "oneOf" && fits > 1) {
                    errors.push(format!("{at}: {fits} variants of {keyword} fit"));
                }
            }
        }
        if let Some(all) = node["allOf"].as_array() {
            for v in all {
                validate(root, v, value, at, errors);
            }
        }
        if let Some(constant) = node.get("const")
            && constant != value
        {
            errors.push(format!("{at}: {value} is not {constant}"));
        }
        if let Some(options) = node["enum"].as_array()
            && !options.contains(value)
        {
            errors.push(format!("{at}: {value} is not one of {options:?}"));
        }
        let types: Vec<&str> = match &node["type"] {
            Value::String(t) => vec![t.as_str()],
            Value::Array(ts) => ts.iter().filter_map(Value::as_str).collect(),
            _ => Vec::new(),
        };
        let type_of = match value {
            Value::Null => "null",
            Value::Bool(_) => "boolean",
            Value::Number(n) if n.is_u64() || n.is_i64() => "integer",
            Value::Number(_) => "number",
            Value::String(_) => "string",
            Value::Array(_) => "array",
            Value::Object(_) => "object",
        };
        let fits = |t: &&str| *t == type_of || (*t == "number" && type_of == "integer");
        if !types.is_empty() && !types.iter().any(fits) {
            errors.push(format!("{at}: {type_of} is not {types:?}"));
        }
        if let Value::Object(map) = value {
            let properties = node["properties"].as_object();
            for required in node["required"].as_array().into_iter().flatten() {
                if !map.contains_key(required.as_str().unwrap()) {
                    errors.push(format!("{at}: no {required}"));
                }
            }
            for (key, item) in map {
                match properties.and_then(|p| p.get(key)) {
                    Some(property) => {
                        validate(root, property, item, &format!("{at}.{key}"), errors)
                    }
                    None if node.get("additionalProperties").is_some() => validate(
                        root,
                        &node["additionalProperties"],
                        item,
                        &format!("{at}.{key}"),
                        errors,
                    ),
                    None if properties.is_some() => {
                        errors.push(format!("{at}: {key} is not in the schema"));
                    }
                    None => {}
                }
            }
        }
        if let (Value::Array(items), Some(item)) = (value, node.get("items")) {
            for (i, v) in items.iter().enumerate() {
                validate(root, item, v, &format!("{at}[{i}]"), errors);
            }
        }
    }

    fn assert_fits(file: &str, value: &impl Serialize) {
        let root = schema(file);
        let value = serde_json::to_value(value).unwrap();
        let mut errors = Vec::new();
        validate(&root, &root, &value, "$", &mut errors);
        assert!(errors.is_empty(), "{file}: {}", errors.join("\n"));
    }

    #[test]
    fn the_summary_of_a_plan_file_fits_its_schema() {
        let path = plan_fixture();
        let response = summary(kind_of(&path).unwrap(), &path).unwrap();
        assert!(response.check.passed, "{:?}", response.check.error);
        assert_eq!(response.format, kix::plan::file::FORMAT);
        let plan = response.plan.as_ref().unwrap();
        assert_eq!(plan.cluster, "c");
        assert_eq!(plan.shown, 2);
        assert!(response.bundle.is_none());
        assert_fits("inspect.schema.json", &response);
    }

    #[test]
    fn the_summary_of_a_bundle_fits_its_schema() {
        let path = bundle_fixture();
        let response = summary(kind_of(&path).unwrap(), &path).unwrap();
        assert!(response.check.passed, "{:?}", response.check.error);
        let bundle = response.bundle.as_ref().unwrap();
        assert_eq!(bundle.cluster.as_deref(), Some("kix-enterprise-test"));
        assert!(!bundle.packages.as_ref().unwrap().is_empty());
        assert_fits("inspect.schema.json", &response);
    }

    /// Return a copy of `path` in `dir` with one byte of its first data
    /// frame flipped, so the header still reads.
    fn tampered(path: &Path, dir: &Path) -> PathBuf {
        let mut bytes = fs::read(path).unwrap();
        let limits = kix::plan::file::LIMITS.widest(kix_bundle::LIMITS);
        let table = kix_container::read_table(&mut std::io::Cursor::new(&bytes), &limits).unwrap();
        let frame = table.frames[1];
        bytes[frame.offset as usize + frame.stored / 2] ^= 1;
        let out = dir.join(path.file_name().unwrap());
        fs::write(&out, bytes).unwrap();
        out
    }

    /// A file that fails its check still gets a summary of its header,
    /// which says it failed, and every part refuses to print.
    #[test]
    fn a_tampered_file_fails_its_check() {
        let dir = tempfile::tempdir().unwrap();
        for fixture in [plan_fixture(), bundle_fixture()] {
            let path = tampered(&fixture, dir.path());
            let kind = kind_of(&path).unwrap();
            let response = summary(kind, &path).unwrap();
            assert!(!response.check.passed);
            assert!(response.check.sha256.is_none());
            assert!(response.check.error.is_some());
            assert_fits("inspect.schema.json", &response);
            let part = InspectPart {
                graph: true,
                ..Default::default()
            };
            let err = match kind {
                Kind::Plan => plan(&path, &part),
                Kind::Bundle => bundle(&path, &part),
            }
            .unwrap_err();
            assert!(
                err.to_string().contains("failed its integrity check"),
                "{err}"
            );
        }
    }

    #[test]
    fn an_object_fits_its_schema() {
        let mut plan = PlanFile::open(open(&plan_fixture()).unwrap()).unwrap();
        let (id, shown) = plan.header().shown.first_key_value().unwrap();
        let (id, shown) = (id.clone(), shown.clone());
        let object = ObjectResponse::Plan {
            old: plan.old_manifest(&id).unwrap(),
            new: plan.new_manifest(&id).unwrap(),
            id,
            package: shown.package,
            rollout: shown.rollout,
        };
        assert_fits("inspect-object.schema.json", &object);
        let object = ObjectResponse::Bundle {
            id: "Namespace/x".into(),
            package: "_cluster".into(),
            manifest: json!({"kind": "Namespace"}),
        };
        assert_fits("inspect-object.schema.json", &object);
    }

    /// The file's length is checked against the widest cap before any of
    /// it is read.
    #[test]
    fn a_file_over_the_cap_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("big.kixplan");
        let file = File::create(&path).unwrap();
        file.set_len(kix::plan::file::MAX_STORED_BYTES.max(kix_bundle::MAX_STORED_BYTES) + 1)
            .unwrap();
        let err = kind_of(&path).unwrap_err().to_string();
        assert!(err.contains("is over"), "{err}");
    }

    #[test]
    fn a_container_of_another_format_is_named() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("other");
        let mut bytes = Vec::new();
        kix_container::write(br#"{"format":"other","version":1}"#, &[], &mut bytes).unwrap();
        fs::write(&path, bytes).unwrap();
        let err = kind_of(&path).unwrap_err().to_string();
        assert!(err.contains("format 'other'"), "{err}");
        fs::write(&path, b"plain text").unwrap();
        let err = kind_of(&path).unwrap_err().to_string();
        assert!(err.contains("not a plan file or a bundle"), "{err}");
    }

    #[test]
    fn unpack_writes_the_header_and_every_file() {
        let dir = tempfile::tempdir().unwrap();
        let out = dir.path().join("plan");
        let (mut file, _) = PlanFile::verify(open(&plan_fixture()).unwrap()).unwrap();
        let header = file.header().clone();
        unpack(&out, &header, &mut file).unwrap();
        let written: kix::plan::file::Header =
            serde_json::from_slice(&fs::read(out.join("header.json")).unwrap()).unwrap();
        assert_eq!(written, header);
        for entry in &header.files {
            let bytes = fs::read(out.join("files").join(&entry.sha256)).unwrap();
            assert_eq!(
                kix_container::hex(&<sha2::Sha256 as sha2::Digest>::digest(&bytes)),
                entry.sha256
            );
        }

        let out = dir.path().join("bundle");
        let (mut bundle, _) = Bundle::read(open(&bundle_fixture()).unwrap()).unwrap();
        let header = bundle.header().clone();
        let open_bundle: &mut OpenBundle<_> = &mut bundle;
        unpack(&out, &header, open_bundle).unwrap();
        assert_eq!(
            fs::read_dir(out.join("files")).unwrap().count(),
            header.files.len()
        );
    }

    /// `--unpack` never writes into a folder that holds anything.
    #[test]
    fn unpack_refuses_a_folder_that_is_not_empty() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("keep"), b"mine").unwrap();
        let (mut file, _) = PlanFile::verify(open(&plan_fixture()).unwrap()).unwrap();
        let header = file.header().clone();
        let err = unpack(dir.path(), &header, &mut file).unwrap_err();
        assert!(err.to_string().contains("is not empty"), "{err}");
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
        let err = unpack(&dir.path().join("keep"), &header, &mut file).unwrap_err();
        assert!(err.to_string().contains("is a file"), "{err}");
    }

    /// Files whose names a crafted header chose.
    struct Named(Vec<&'static str>);

    impl Files for Named {
        type Error = ContainerError;
        fn count(&self) -> usize {
            self.0.len()
        }
        fn name(&self, i: usize) -> &str {
            self.0[i]
        }
        fn read_file(&mut self, _: usize) -> Result<Vec<u8>, ContainerError> {
            Ok(b"x".to_vec())
        }
    }

    /// A name that would leave `files/`, or name it, is refused before
    /// anything is written, even if a format's reader let it through.
    #[test]
    fn unpack_writes_no_file_outside_its_folder() {
        for name in [
            "../escape",
            "a/b",
            "/etc/passwd",
            "..",
            ".",
            "",
            "a\\b",
            "nul\0",
        ] {
            let dir = tempfile::tempdir().unwrap();
            let out = dir.path().join("out");
            let err = unpack(&out, &json!({}), &mut Named(vec!["fine", name])).unwrap_err();
            assert!(
                err.to_string().contains("not a plain file name"),
                "{name:?}: {err}"
            );
            assert!(!out.exists(), "{name:?}");
        }
        let dir = tempfile::tempdir().unwrap();
        let err = unpack(dir.path(), &json!({}), &mut Named(vec!["same", "same"])).unwrap_err();
        assert!(err.to_string().contains("cannot write"), "{err}");
    }
}
