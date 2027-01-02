//! Export a built cluster activation as Kubernetes YAML.
//!
//! By default the export strips all `kix.run/*` annotations and omits
//! Kix-internal custom resources (`Activation`, `PackageInstance`), producing
//! standard Kubernetes YAML for tools such as `kubectl`, Flux, or Argo CD.
//! `--with-kix-metadata` keeps the annotations and all manifests so auditors
//! can trace which build produced each resource.
//!
//! Files are written to `<out>/<namespace>/<Kind>-<name>.yaml`, matching the
//! layout expected by `manifest::serialize::load_manifests_from_dir` so
//! `kix diff --from <dir>` can compare against an exported tree.

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use miette::{IntoDiagnostic, Result, miette};
use serde_json::Value;

use kix::eval::build_files::BuildFiles;
use kix::eval::library_record::read_warnings;
use kix::eval::nix::eval_activation_index;
use kix::eval::store;
use kix::manifest::hash::strip_kix_annotations;
use kix::manifest::serialize::strip_nulls;
use kix::manifest::types::{CLUSTER_SCOPED, ResourceId};

use crate::cli::ExportArgs;
use crate::output;

use super::CommandContext;

const DEFAULT_OUT_DIR: &str = "./kix-export";

pub fn run(args: &ExportArgs, ctx: &mut CommandContext) -> Result<()> {
    if let Some(consumer) = &args.interface {
        return export_interface(args, consumer, ctx);
    }

    crate::esay!("Building cluster '{}'...", args.cluster);
    // Build the full stamped graph. Without `--with-kix-metadata`, Kix
    // annotations are stripped below.
    let status = |msg: &str| {
        crate::esay!("  {msg}");
    };
    let build = super::build_flake(
        &ctx.global,
        &args.cluster,
        &status,
        super::ACTIVATION_BUILD_FAILED,
    )?;
    let graph = build.graph();

    let out_arg = args.out.as_deref().unwrap_or(DEFAULT_OUT_DIR);
    let out_dir = PathBuf::from(out_arg);
    if out_dir.exists() {
        if !args.force {
            return Err(miette!(
                "output directory '{}' already exists; pass --force to overwrite",
                out_arg
            ));
        }
        // Remove the previous export directory before writing so stale YAML
        // files do not survive into a later `kubectl apply -R`. Because `--out`
        // is user input, refuse to delete a directory that contains anything
        // other than exported `.yaml` files.
        if let Some(intruder) = super::out_dir::first_foreign_entry(&out_dir, &[])? {
            return Err(miette!(
                "cannot overwrite '{}': it contains '{}', which Kix does not recognize as an exported file. \
                 Remove the directory yourself, or export somewhere else.",
                out_arg,
                intruder.display()
            ));
        }
        fs::remove_dir_all(&out_dir).into_diagnostic()?;
    }
    fs::create_dir_all(&out_dir).into_diagnostic()?;

    let mut written = 0usize;
    let mut skipped_internal = 0usize;

    for node in graph.resources.values() {
        let manifest = &node.manifest;
        let rid = ResourceId::from_value(manifest);

        // Omit Kix-internal custom resources that only apply to Kix
        // deployments, unless the export keeps Kix's metadata.
        if !args.with_kix_metadata
            && kix::manifest::lifecycle::is_kix_internal_kind(rid.group_kind())
        {
            skipped_internal += 1;
            continue;
        }

        let transformed = transform_manifest(manifest, args.with_kix_metadata);
        let yaml = manifest_to_yaml(&transformed)?;
        let path = output_path_for(&out_dir, &rid);

        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).into_diagnostic()?;
        }
        fs::write(&path, yaml).into_diagnostic()?;
        written += 1;
    }

    let mode = if args.with_kix_metadata {
        "with Kix metadata"
    } else {
        "plain Kubernetes YAML"
    };
    crate::esay!();
    crate::esay!(
        "  {} {} resources to {} ({mode})",
        output::green("Exported"),
        written,
        out_dir.display(),
    );
    if skipped_internal > 0 {
        crate::esay!(
            "  {} {} kix-internal CRs (Activation, PackageInstance)",
            output::dim("Skipped"),
            skipped_internal,
        );
    }

    Ok(())
}

/// Evaluate the cluster's activation index and emit the exact interface file
/// bytes for `consumer`, preserving the SHA-256 recorded on the platform's
/// Activation record.
fn export_interface(args: &ExportArgs, consumer: &str, ctx: &mut CommandContext) -> Result<()> {
    let flake_path = super::project_to_evaluate(&ctx.global.flake)?;
    let spinner = output::spinner(format!("Evaluating cluster '{}'...", args.cluster));
    let status = |msg: &str| {
        if let Some(sp) = &spinner {
            sp.set_message(msg.to_string());
        }
    };
    let index = match eval_activation_index(
        &flake_path,
        &args.cluster,
        &ctx.global.input_overrides(),
        &status,
    ) {
        Ok(path) => path,
        Err(kix::eval::error::KixEvalError::ClusterNotFound { name }) => {
            if let Some(sp) = &spinner {
                sp.finish_and_clear();
            }
            return Err(miette!("{}", ctx.cluster_not_found(name)));
        }
        Err(e) => {
            if let Some(sp) = &spinner {
                sp.finish_and_clear();
            }
            return Err(miette!("{}: {e}", super::ACTIVATION_BUILD_FAILED));
        }
    };
    if let Some(sp) = &spinner {
        sp.finish_and_clear();
    }

    let files = BuildFiles::read(&index).into_diagnostic()?;
    let warnings = read_warnings(files.warnings.as_ref());
    output::library_warnings(&warnings);

    let Some(interface_path) = files.interfaces.get(consumer) else {
        return Err(missing_consumer_error(
            &args.cluster,
            consumer,
            &files.interfaces,
        ));
    };

    let on_disk = store::disk_path(interface_path).into_diagnostic()?;
    let bytes = fs::read(&on_disk).into_diagnostic()?;

    if let Some(out_arg) = &args.out {
        let out_path = PathBuf::from(out_arg);
        if out_path.exists() {
            if out_path.is_dir() {
                return Err(miette!(
                    "'{}' is a directory; pass a file path to --out with --interface",
                    out_arg
                ));
            }
            if !args.force {
                return Err(miette!(
                    "output file '{}' already exists; pass --force to overwrite",
                    out_arg
                ));
            }
        }
        if let Some(parent) = out_path.parent()
            && !parent.as_os_str().is_empty()
        {
            fs::create_dir_all(parent).into_diagnostic()?;
        }
        fs::write(&out_path, &bytes).into_diagnostic()?;
        crate::esay!(
            "  {} interface for '{}' to {}",
            output::green("Exported"),
            consumer,
            out_path.display()
        );
    } else {
        let mut stdout = std::io::stdout().lock();
        stdout.write_all(&bytes).into_diagnostic()?;
        stdout.flush().into_diagnostic()?;
    }

    Ok(())
}

fn missing_consumer_error(
    cluster: &str,
    consumer: &str,
    interfaces: &std::collections::BTreeMap<String, PathBuf>,
) -> miette::Report {
    if interfaces.is_empty() {
        miette!(
            "cluster '{cluster}' declares no consumers.\n\
             Next: add `consumers.{consumer}` to '{cluster}' and run the command again."
        )
    } else {
        let names: Vec<&str> = interfaces.keys().map(String::as_str).collect();
        miette!(
            "cluster '{cluster}' has no consumer '{consumer}'.\n\
             Declared consumers: {}\n\
             Next: run the command again with one of the consumer names above.",
            names.join(", ")
        )
    }
}

/// Strip nulls from `manifest`, and unless `with_kix_metadata` also strip
/// `kix.run/*` annotations.
fn transform_manifest(manifest: &Value, with_kix_metadata: bool) -> Value {
    let mut v = manifest.clone();
    if !with_kix_metadata {
        strip_kix_annotations(&mut v);
    }
    strip_nulls(&mut v);
    v
}

/// Serialize a single manifest to sorted-key YAML matching snapshot output.
fn manifest_to_yaml(manifest: &Value) -> Result<String> {
    // Use the single-slice multi-document serializer because `manifest::serialize`
    // only exposes a flat directory writer.
    let yaml = kix::manifest::serialize::manifests_to_yaml(std::slice::from_ref(manifest))
        .map_err(|e| miette!("failed to serialize manifest: {e}"))?;
    Ok(yaml)
}

/// Return the output path `<out>/<namespace>/<Kind>-<name>.yaml` (using
/// `_cluster` for cluster-scoped resources).
fn output_path_for(out_dir: &Path, rid: &ResourceId) -> PathBuf {
    let ns = if rid.namespace.is_empty() {
        CLUSTER_SCOPED
    } else {
        rid.namespace.as_str()
    };
    let filename = format!("{}-{}.yaml", rid.kind, rid.name);
    out_dir.join(ns).join(filename)
}
