//! Terminal text and GitHub-flavored Markdown rendering for `kix plan`,
//! `kix diff`, `kix deploy`, `kix gc`, and `kix rollback`.
//!
//! Renders package-grouped, changes-only summaries (inspired by `nvd`) with
//! resource-level diffs in verbose mode. The underlying diff
//! ([`kix::plan::PackageDiff`]) and plan document
//! ([`kix::plan::document::Plan`]) are computed in `kix`; this module and
//! [`render`] format them for display.

pub mod migrations;
pub mod progress;
pub mod render;

use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::{BufReader, BufWriter};
use std::path::Path;

use miette::miette;

use kix::cluster::apply::{ChangeAction, RerunReason};
use kix::cluster::inventory::SharedOrphan;
use kix::cluster::migrate::DataHeld;
use kix::cluster::scheduler::{DeployPlan, PrunePolicy};
use kix::cluster::stream::NodeId;
use kix::eval::store_graph::StoreGraph;
use kix::manifest::diff::DiffConfig;
use kix::manifest::diff::display::format_diffs;
use kix::manifest::lifecycle::{KeptWhenRemoved, NeverPruned};
use kix::manifest::types::ResourceId;
use kix::plan::document::{DataVersionChange, Plan, PlanFlags, Replaced};
use kix::plan::file;
use kix::plan::{
    CLUSTER_LEVEL_KEY, CheckedPlan, PackageChangeDiff, PackageDiff, PackageInfo, without_secrets,
};

use crate::output;

/// Write `doc` (a plan generated at `--detail manifests`) and the dependency
/// graph of `build` to `path` as a `.kixplan` file, returning its SHA-256 hex
/// digest.
///
/// Writes to a temporary file in the same directory, verifies it with
/// [`file::PlanFile::verify`], and atomically renames it into place so an
/// invalid plan file is never left at `path`.
pub(crate) fn save(doc: Plan, build: &StoreGraph, path: &Path) -> miette::Result<String> {
    let graph = file::graph_of(build).map_err(|e| miette!("{e}"))?;
    let dir = match path.parent() {
        Some(d) if !d.as_os_str().is_empty() => d,
        _ => Path::new("."),
    };
    let mut temp = tempfile::NamedTempFile::new_in(dir)
        .map_err(|e| miette!("cannot write in {}: {e}", dir.display()))?;
    file::write(doc, graph, BufWriter::new(temp.as_file_mut())).map_err(|e| {
        if e.kind() == std::io::ErrorKind::InvalidInput {
            miette!(
                "cannot write plan file {path}: {e}; {path} was not written. Next: plan fewer objects in this cluster, or run `kix plan` or `kix diff` without `--out`.",
                path = path.display()
            )
        } else {
            miette!("cannot write the plan {}: {e}", path.display())
        }
    })?;
    let stored = temp
        .as_file()
        .metadata()
        .map_err(|e| miette!("cannot read back the plan {}: {e}", path.display()))?
        .len();
    if stored > file::MAX_STORED_BYTES {
        return Err(miette!(
            "cannot write plan file {path}: the saved file would be {stored} bytes, over the 64 MiB limit ({} bytes); {path} was not written. Next: plan fewer objects in this cluster, or run `kix plan` or `kix diff` without `--out`.",
            file::MAX_STORED_BYTES,
            path = path.display()
        ));
    }
    let written = std::fs::File::open(temp.path())
        .map_err(|e| miette!("cannot read back the plan {}: {e}", path.display()))?;
    let (_, sha256) = file::PlanFile::verify(BufReader::new(written))
        .map_err(|e| miette!("the plan did not make a valid plan file: {e}"))?;
    temp.persist(path)
        .map_err(|e| miette!("cannot write the plan {}: {e}", path.display()))?;
    Ok(sha256)
}

fn render_change_markdown(out: &mut String, c: &PackageChangeDiff) {
    use std::fmt::Write;
    // The cluster-level group has no version on either side.
    let ver_str = match (c.old_version.as_deref(), c.new_version.as_deref()) {
        (None, None) => String::new(),
        (old, new) if old == new => format!(" {}", new.unwrap_or_default()),
        (old, new) => format!(" {} → {}", old.unwrap_or("?"), new.unwrap_or("?")),
    };

    let mut parts = Vec::new();
    if !c.resource_diffs.is_empty() {
        parts.push(format!("{} changed", c.resource_diffs.len()));
    }
    if !c.added_resources.is_empty() {
        parts.push(format!("{} added", c.added_resources.len()));
    }
    let (removed, kept) = c.removed_and_kept();
    if !removed.is_empty() {
        parts.push(format!("{} removed", removed.len()));
    }
    if !kept.is_empty() {
        parts.push(format!("{} kept", kept.len()));
    }
    if !c.dep_affected_resources.is_empty() {
        parts.push(format!(
            "{} tracking annotation only",
            c.dep_affected_resources.len()
        ));
    }
    let detail = if parts.is_empty() {
        String::new()
    } else {
        format!(" ({})", parts.join(", "))
    };

    let _ = writeln!(out, "<details>");
    let _ = writeln!(
        out,
        "<summary><code>{}</code>{}{detail}</summary>",
        output::printable(&c.key),
        output::printable(&ver_str)
    );
    let _ = writeln!(out);

    if !c.added_resources.is_empty() {
        let _ = writeln!(out, "**Added resources:**");
        let _ = writeln!(out);
        for id in &c.added_resources {
            let _ = writeln!(out, "- `{}`", id);
        }
        let _ = writeln!(out);
    }
    if !removed.is_empty() {
        let _ = writeln!(out, "**Removed resources:**");
        let _ = writeln!(out);
        for id in &removed {
            let _ = writeln!(out, "- `{}`", id);
        }
        let _ = writeln!(out);
    }
    if !kept.is_empty() {
        let _ = writeln!(out, "**Left the build, never deleted automatically:**");
        let _ = writeln!(out);
        for id in &kept {
            let _ = writeln!(out, "- `{}`", id);
        }
        let _ = writeln!(out);
    }
    if !c.resource_diffs.is_empty() {
        let _ = writeln!(out, "**Modified resources:**");
        let _ = writeln!(out);
        for (id, diffs) in &c.resource_diffs {
            let _ = writeln!(out, "- `{}` ({} diffs)", id, diffs.len());
        }
        let _ = writeln!(out);
    }
    if !c.dep_affected_resources.is_empty() {
        let _ = writeln!(
            out,
            "**Tracking annotation only (dependency changed, no spec change or restart):**"
        );
        let _ = writeln!(out);
        for id in &c.dep_affected_resources {
            let _ = writeln!(out, "- `{}`", id);
        }
        let _ = writeln!(out);
    }

    let _ = writeln!(out, "</details>");
    let _ = writeln!(out);
}

/// Render a `PackageDiff` as GitHub-flavored markdown suitable for a PR comment.
/// Uses collapsed `<details>` blocks so a large diff doesn't flood the comment.
pub fn render_package_diff_markdown(diff: &PackageDiff) -> String {
    use std::fmt::Write;
    let mut out = String::new();

    let added = diff.added.len();
    let removed = diff.removed.len();
    let changed = diff.changed.len();

    let _ = writeln!(out, "### kix diff");
    let _ = writeln!(out);

    if !diff.has_changes() {
        let _ = writeln!(
            out,
            "No package-level changes ({} unchanged).",
            diff.unchanged
        );
        return out;
    }

    let totals = diff.resource_totals();

    let replaced = match diff.replaces.len() {
        0 => String::new(),
        n => format!(", {n} object(s) replaced"),
    };
    let _ = writeln!(
        out,
        "**Plan:** {changed} updated, {added} added, {removed} removed, {} unchanged{replaced}",
        diff.unchanged
    );
    for r in &diff.replaces {
        let _ = writeln!(out, "- ↻ {}", replace_line(r));
    }
    for s in data_version_sections(&diff.data_version_changes) {
        let _ = writeln!(out);
        let _ = writeln!(out, "#### :warning: {} ({})", s.title, s.lines.len());
        let _ = writeln!(out);
        for line in &s.lines {
            let _ = writeln!(out, "- {line}");
        }
        let _ = writeln!(out);
        let _ = writeln!(out, "{}", s.note);
        let _ = writeln!(out);
    }
    if totals.any() {
        let kept = if totals.kept > 0 {
            format!(", {} kept (never deleted automatically)", totals.kept)
        } else {
            String::new()
        };
        let _ = writeln!(
            out,
            "**Resources:** {} changed in content{kept}, {} tracking annotation only (no spec change or restart)",
            totals.real_content, totals.dep_affected,
        );
    }
    let _ = writeln!(out);

    if !diff.added.is_empty() {
        let _ = writeln!(out, "#### Added packages");
        let _ = writeln!(out);
        for p in &diff.added {
            let ver = p
                .version
                .as_deref()
                .map(|v| format!(" `{}`", output::printable(v)))
                .unwrap_or_default();
            let _ = writeln!(
                out,
                "- `{}`{ver} ({})",
                output::printable(&p.key),
                counts(p)
            );
        }
        let _ = writeln!(out);
    }

    if !diff.removed.is_empty() {
        let _ = writeln!(out, "#### Removed packages");
        let _ = writeln!(out);
        for p in &diff.removed {
            let ver = p
                .version
                .as_deref()
                .map(|v| format!(" `{}`", output::printable(v)))
                .unwrap_or_default();
            let _ = writeln!(
                out,
                "- `{}`{ver} ({})",
                output::printable(&p.key),
                counts(p)
            );
            for id in &p.kept {
                let _ = writeln!(out, "  - kept, never deleted automatically: `{id}`");
            }
        }
        let _ = writeln!(out);
    }

    if !diff.changed.is_empty() {
        let _ = writeln!(out, "#### Changed packages");
        let _ = writeln!(out);
        for c in &diff.changed {
            render_change_markdown(&mut out, c);
        }
    }

    if let Some(c) = &diff.cluster_level {
        let _ = writeln!(out, "#### Cluster-level resources");
        let _ = writeln!(out);
        render_change_markdown(&mut out, c);
    }

    if let Some(a) = &diff.activation {
        let _ = writeln!(
            out,
            "**Deployment record:** `{}` → `{}`",
            a.old.as_deref().unwrap_or("(none)"),
            a.new.as_deref().unwrap_or("(none)"),
        );
        let _ = writeln!(out);
    }

    out
}

/// Render the package-grouped text plan that [`print_checked`] prints,
/// showing only changed packages.
pub fn render_package_plan(diff: &PackageDiff, verbose: bool) -> String {
    use std::fmt::Write;
    let mut out = String::new();
    let color = output::color_enabled();
    let config = DiffConfig::new("old", "new");

    let mut by_ns: BTreeMap<String, Vec<PlanEntry>> = BTreeMap::new();

    for p in &diff.added {
        let (ns, name) = split_key(&p.key);
        by_ns.entry(ns).or_default().push(PlanEntry::Added(name, p));
    }
    for p in &diff.removed {
        let (ns, name) = split_key(&p.key);
        by_ns
            .entry(ns)
            .or_default()
            .push(PlanEntry::Removed(name, p));
    }
    for c in &diff.changed {
        let (ns, name) = split_key(&c.key);
        by_ns
            .entry(ns)
            .or_default()
            .push(PlanEntry::Changed(name, c));
    }
    if let Some(c) = &diff.cluster_level {
        by_ns
            .entry(CLUSTER_LEVEL_KEY.to_string())
            .or_default()
            .push(PlanEntry::Changed("cluster-level resources", c));
    }

    if by_ns.is_empty() {
        return out;
    }

    let _ = writeln!(out);
    for (ns, entries) in &by_ns {
        let _ = writeln!(out, "  {}", output::bold(&output::printable(ns)));
        for entry in entries {
            match entry {
                PlanEntry::Added(name, info) => {
                    let name = &output::printable(name);
                    let ver = &output::printable(info.version.as_deref().unwrap_or(""));
                    let ver_str = if ver.is_empty() {
                        String::new()
                    } else {
                        format!(" {ver}")
                    };
                    let _ = writeln!(
                        out,
                        "    {} {}{} ({} resources)",
                        output::green("+"),
                        output::green(name),
                        ver_str,
                        info.resource_count,
                    );
                }
                PlanEntry::Removed(name, info) => {
                    let name = &output::printable(name);
                    let ver = &output::printable(info.version.as_deref().unwrap_or(""));
                    let ver_str = if ver.is_empty() {
                        String::new()
                    } else {
                        format!(" {ver}")
                    };
                    let _ = writeln!(
                        out,
                        "    {} {}{} ({})",
                        output::red("-"),
                        output::red(name),
                        ver_str,
                        counts(info),
                    );
                    if verbose {
                        for id in &info.kept {
                            write_kept_line(&mut out, id);
                        }
                    }
                }
                PlanEntry::Changed(name, change) => {
                    let name = &output::printable(name);
                    let old_ver = &output::printable(change.old_version.as_deref().unwrap_or(""));
                    let new_ver = &output::printable(change.new_version.as_deref().unwrap_or(""));
                    let ver_str =
                        if !old_ver.is_empty() && !new_ver.is_empty() && old_ver != new_ver {
                            format!(" {} -> {}", old_ver, new_ver)
                        } else if !new_ver.is_empty() {
                            format!(" {new_ver}")
                        } else {
                            String::new()
                        };

                    let mut parts = Vec::new();
                    if !change.resource_diffs.is_empty() {
                        parts.push(format!("{} changed", change.resource_diffs.len()));
                    }
                    if !change.added_resources.is_empty() {
                        parts.push(format!("{} added", change.added_resources.len()));
                    }
                    let (removed, kept) = change.removed_and_kept();
                    if !removed.is_empty() {
                        parts.push(format!("{} removed", removed.len()));
                    }
                    if !kept.is_empty() {
                        parts.push(format!("{} kept", kept.len()));
                    }
                    if !change.dep_affected_resources.is_empty() {
                        parts.push(format!(
                            "{} tracking annotation only",
                            change.dep_affected_resources.len()
                        ));
                    }
                    let detail = if parts.is_empty() {
                        String::new()
                    } else {
                        format!(" ({})", parts.join(", "))
                    };

                    let _ = writeln!(
                        out,
                        "    {} {}{}{}",
                        output::yellow("~"),
                        output::yellow(name),
                        ver_str,
                        detail,
                    );

                    if verbose {
                        for id in &change.added_resources {
                            let _ = writeln!(
                                out,
                                "      {} {}",
                                output::green("+"),
                                output::green(&id.to_string()),
                            );
                        }
                        for id in &removed {
                            let _ = writeln!(
                                out,
                                "      {} {}",
                                output::red("-"),
                                output::red(&id.to_string()),
                            );
                        }
                        for id in &kept {
                            write_kept_line(&mut out, id);
                        }
                        for (id, diffs) in &change.resource_diffs {
                            let _ = writeln!(
                                out,
                                "      {} {}",
                                output::yellow("~"),
                                output::yellow(&id.to_string()),
                            );
                            let labels = diff.labels.get(id);
                            for (i, d) in diffs.iter().enumerate() {
                                let shown = without_secrets(
                                    id.group_kind() == kix::manifest::kinds::SECRET,
                                    d,
                                );
                                let formatted = format_diffs(
                                    std::slice::from_ref(&shown),
                                    &config,
                                    color,
                                    true,
                                );
                                let tag = labels
                                    .and_then(|l| l.get(i))
                                    .map(|l| render::label_tag(l))
                                    .unwrap_or_default();
                                for (n, line) in formatted.lines().enumerate() {
                                    if n == 0 && !tag.is_empty() {
                                        let _ = writeln!(out, "        {line}  {tag}");
                                    } else {
                                        let _ = writeln!(out, "        {line}");
                                    }
                                }
                            }
                        }
                        for id in &change.dep_affected_resources {
                            let _ = writeln!(
                                out,
                                "      {} {} {}",
                                output::dim("~"),
                                output::dim(&id.to_string()),
                                output::dim(
                                    "(tracking annotation only; no spec change or restart)"
                                ),
                            );
                        }
                    }
                }
            }
        }
    }
    out
}

/// Format the resource count summary for `info` (e.g., `3 resources` or
/// `2 removed, 1 kept`).
fn counts(info: &PackageInfo) -> String {
    if info.kept.is_empty() {
        return format!("{} resources", info.resource_count);
    }
    let removed = info.resource_count - info.kept.len();
    if removed == 0 {
        format!("{} kept", info.kept.len())
    } else {
        format!("{removed} removed, {} kept", info.kept.len())
    }
}

/// Write a line for a resource that left the build but is never deleted
/// automatically.
fn write_kept_line(out: &mut String, id: &ResourceId) {
    use std::fmt::Write;
    let _ = writeln!(
        out,
        "      {} {} {}",
        output::yellow("!"),
        output::yellow(&id.to_string()),
        output::dim("(kept; never deleted automatically)"),
    );
}

/// Print resources that left the build and are retained because deleting them
/// would also delete objects outside the build.
/// Why the objects a never-pruned list shows are candidates for deletion.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeptFrom {
    /// They were in an earlier build of this cluster and left it.
    LeftTheBuild,
    /// A full scan found them on the cluster. Some may never have been in
    /// this cluster's build, such as objects that name no deployment record.
    FullScan,
}

pub fn print_never_pruned(kept: &[ResourceId], keep: &KeptWhenRemoved, from: KeptFrom) {
    print!("{}", render_never_pruned(kept, keep, from));
}

/// Render the objects that no prune deletes: those whose package keeps them
/// when removed (`keep`), then those whose kind Kix never deletes, each
/// group with a heading that says why they came up for deletion only where
/// `from` makes that true.
pub fn render_never_pruned(kept: &[ResourceId], keep: &KeptWhenRemoved, from: KeptFrom) -> String {
    let (declared, kinds): (Vec<ResourceId>, Vec<ResourceId>) = kept
        .iter()
        .cloned()
        .partition(|rid| keep.never_pruned(rid) == Some(NeverPruned::Declared));
    let mut out = render_kept_declared(&declared, from);
    out.push_str(&render_kept_kinds(&kinds, from));
    out
}

/// Render the objects kept because their package set `whenRemoved =
/// "keep"` on them.
fn render_kept_declared(kept: &[ResourceId], from: KeptFrom) -> String {
    use std::fmt::Write;
    let mut out = String::new();
    if kept.is_empty() {
        return out;
    }
    let _ = writeln!(out);
    let count = kept.len();
    let what = match from {
        KeptFrom::LeftTheBuild => format!("{count} left the build, `whenRemoved = \"keep\"`"),
        KeptFrom::FullScan if count == 1 => "1 object, `whenRemoved = \"keep\"`".to_string(),
        KeptFrom::FullScan => format!("{count} objects, `whenRemoved = \"keep\"`"),
    };
    let _ = writeln!(out, "{} ({what}):", output::bold("Kept on the cluster"));
    for rid in kept {
        let _ = writeln!(out, "    {} {}", output::yellow("!"), rid);
    }
    let note = if count == 1 {
        "This object was deployed with `whenRemoved = \"keep\"`, so `kix deploy --prune`, \
         the Kix operator, and `kix gc` will not delete it. Delete it with `kubectl` if \
         you no longer need it."
    } else {
        "These objects were deployed with `whenRemoved = \"keep\"`, so `kix deploy --prune`, \
         the Kix operator, and `kix gc` will not delete them. Delete them with `kubectl` if \
         you no longer need them."
    };
    let _ = writeln!(out, "  {}", output::dim(note));
    out
}

/// Render the objects kept because Kix never deletes their kind.
fn render_kept_kinds(kept: &[ResourceId], from: KeptFrom) -> String {
    use std::fmt::Write;
    let mut out = String::new();
    if kept.is_empty() {
        return out;
    }
    let _ = writeln!(out);
    let count = kept.len();
    let what = match from {
        KeptFrom::LeftTheBuild => format!("{count} left the build, never deleted automatically"),
        KeptFrom::FullScan if count == 1 => "1 object, never deleted automatically".to_string(),
        KeptFrom::FullScan => format!("{count} objects, never deleted automatically"),
    };
    let _ = writeln!(out, "{} ({what}):", output::bold("Kept on the cluster"));
    for rid in kept {
        let _ = writeln!(out, "    {} {}", output::yellow("!"), rid);
    }
    let _ = writeln!(
        out,
        "  {}",
        output::dim(
            "Deleting a Namespace deletes every resource in it, and deleting a \
             CustomResourceDefinition deletes every resource of that kind. \
             Delete them with `kubectl` if that is intended."
        ),
    );
    out
}

/// Return the [`kix::plan::document::KixBuild`] metadata for this CLI binary.
pub fn kix_build() -> kix::plan::document::KixBuild {
    kix::plan::document::KixBuild::current(&kix::version::running().to_string())
}

/// Print the plan every command that deploys shows for `checked`: the
/// package plan and its summary, the Jobs that run again, and the orphans,
/// with what happens to them (`fate`).
///
/// The whole plan goes through [`output::progress_text`], which `-q` does
/// not silence, because a command that asks to go on prints its plan even
/// under `-q` ([`output::shows_prompt_subject`]).
pub fn print_checked(checked: &CheckedPlan, fate: &str, verbose: bool) {
    let reapplied = checked
        .objects()
        .writes
        .iter()
        .filter(|w| w.change == kix::plan::document::WriteChange::Reapplied)
        .count();
    let reruns = render_reruns(
        checked.plan(),
        &[RerunReason::Changed, RerunReason::LastRunFailed],
    );
    let orphans = render_plan_orphans(
        checked.orphans(),
        checked.orphan_markers(),
        checked.keep(),
        &checked.orphans_holding_data(),
        fate,
        checked.flags().prune,
        verbose,
    );
    output::progress_text(&render_checked(
        checked.pkg_diff(),
        reapplied,
        &reruns,
        &orphans,
        verbose,
    ));
}

/// Join the parts [`print_checked`] prints: the package plan of `diff`, its
/// summary, the Jobs that run again (`reruns`), the replaces, the data that
/// may move to another version, and the orphans.
fn render_checked(
    diff: &PackageDiff,
    reapplied: usize,
    reruns: &str,
    orphans: &str,
    verbose: bool,
) -> String {
    format!(
        "{}{}\n{reruns}{}{}{orphans}",
        render_package_plan(diff, verbose),
        render_plan_summary(diff, reapplied),
        render_replaces(&diff.replaces, true),
        render_data_version_changes(&diff.data_version_changes),
    )
}

/// Return what a run of a plan made with `flags` does with the orphans of
/// `cluster`. `connected` says whether the plan has read the cluster.
pub fn orphans_fate(flags: &PlanFlags, connected: bool, cluster: &str) -> String {
    match flags.prune {
        PrunePolicy::Skip => {
            "still on the cluster (`--skip-orphan-check`, not deleted)".to_string()
        }
        // A plan that has not read the cluster cannot yet tell which orphans
        // another Kix cluster deploys.
        PrunePolicy::Delete if flags.prune_first && !connected => {
            "to be deleted before the apply (`--prune-first`) except any still deployed by \
            another Kix cluster (checked once connected)"
                .to_string()
        }
        PrunePolicy::Delete if flags.prune_first => {
            "to be deleted before the apply (`--prune-first`)".to_string()
        }
        PrunePolicy::Delete if !connected => "to be deleted after the apply (`--prune`) except \
            any still deployed by another Kix cluster (checked once connected)"
            .to_string(),
        PrunePolicy::Delete => "to be deleted after the apply (`--prune`)".to_string(),
        PrunePolicy::WarnOnly => kept_orphans_fate(cluster),
    }
}

/// Return the fate of orphans a deploy or rollback of `cluster` keeps
/// without `--prune`. The new Activation records them under
/// `status.orphansKeptFrom`.
pub fn kept_orphans_fate(cluster: &str) -> String {
    format!(
        "still on the cluster (run {} to delete them)",
        kept_orphans_cleanup(cluster)
    )
}

/// Return the command that deletes the orphans a deploy or rollback of
/// `cluster` kept. Every message that names it calls this. `kix gc` keeps the
/// Active build, so it never undoes a rollback, as `kix deploy --prune` would.
pub fn kept_orphans_cleanup(cluster: &str) -> String {
    format!("`kix gc {cluster}`")
}

/// Render the orphaned and protected-resource sections of a deploy or rollback
/// plan. `fate` describes how prunable orphans will be handled, while kinds
/// protected by `lifecycle::never_pruned` are listed separately.
///
/// The orphans in `markers` are import markers an older Kix applied. A
/// cluster first deployed by such a release can hold many, so they get one
/// line of their own after the other orphans. They are listed one by one
/// when `verbose` is set, or when the run deletes them (`prune` is
/// [`PrunePolicy::Delete`]), so a delete always names what it deletes.
///
/// Each orphan in `holding_data` holds data or may hold data. Its line says
/// which, and the count line says how many there are of each, so a reader
/// sees which deletes may delete data.
pub fn render_plan_orphans(
    orphans: &[ResourceId],
    markers: &HashSet<ResourceId>,
    keep: &KeptWhenRemoved,
    holding_data: &HashMap<ResourceId, DataHeld>,
    fate: &str,
    prune: PrunePolicy,
    verbose: bool,
) -> String {
    use std::fmt::Write;
    let mut out = String::new();
    let (prunable, kept) = keep.split_kept(orphans.to_vec());
    let (marked, objects): (Vec<ResourceId>, Vec<ResourceId>) =
        prunable.into_iter().partition(|rid| markers.contains(rid));
    if !objects.is_empty() {
        let data_of = |rid: &ResourceId| holding_data.get(rid).copied().unwrap_or(DataHeld::No);
        let count = |held: DataHeld| objects.iter().filter(|r| data_of(r) == held).count();
        let counts: Vec<String> = [
            match count(DataHeld::Yes) {
                0 => None,
                1 => Some("1 holds data".to_string()),
                n => Some(format!("{n} hold data")),
            },
            match count(DataHeld::NotDeclared) + count(DataHeld::NotRead) {
                0 => None,
                n => Some(format!("{n} may hold data")),
            },
        ]
        .into_iter()
        .flatten()
        .collect();
        let held = if counts.is_empty() {
            String::new()
        } else {
            format!(" ({})", output::yellow(&counts.join(", ")))
        };
        let _ = writeln!(
            out,
            "  {} object(s) left the build{held}, {fate}:",
            output::red(&objects.len().to_string())
        );
        for rid in &objects {
            let note = holds_data_note(data_of(rid));
            let _ = writeln!(out, "    {} {}{note}", output::red("-"), rid.display_id());
        }
    }
    if !marked.is_empty() {
        let _ = write!(
            out,
            "  {} unused import marker(s) from an earlier version of Kix, {fate}. \
             Your imported resources are unaffected; Kix no longer creates marker objects for them",
            output::red(&marked.len().to_string())
        );
        if verbose || prune == PrunePolicy::Delete {
            let _ = writeln!(out, ":");
            for rid in &marked {
                let _ = writeln!(out, "    {} {}", output::red("-"), rid.display_id());
            }
        } else {
            let _ = writeln!(out, ". Run with `-v` to list them.");
        }
    }
    out.push_str(&render_never_pruned(&kept, keep, KeptFrom::LeftTheBuild));
    out
}

/// Return the note that ends the line of an object a command deletes when
/// the object holds data or may hold data, or an empty string. Every list
/// of deletes marks such objects with it.
pub fn holds_data_note(held: DataHeld) -> String {
    match data_held(held) {
        "" => String::new(),
        data => format!("  {}", output::yellow(data)),
    }
}

/// Return what a plan says of the data an object holds, or nothing for an
/// object without data.
fn data_held(held: DataHeld) -> &'static str {
    match held {
        DataHeld::No => "",
        DataHeld::Yes => "(holds data)",
        DataHeld::NotDeclared => "(may hold data: not declared)",
        DataHeld::NotRead => "(may hold data: not read)",
    }
}

/// Print each orphan retained because another Kix cluster still deploys it.
/// The plan printers here print even under `-q`, so the caller decides
/// whether the plan shows.
pub fn print_shared(shared: &[SharedOrphan]) {
    for s in shared {
        output::progress_text(&format!(
            "  {} prune: {}\n",
            output::yellow("="),
            s.describe()
        ));
    }
}

/// Print each object the deploy replaces because the build changes a field
/// that Kubernetes does not let change on a live object: the fields, and
/// what the replace does to the pods and claims it owns and to its data.
/// `checked` says that a dry run checked the new objects.
pub fn print_replaces(replaces: &[Replaced], checked: bool) {
    output::progress_text(&render_replaces(replaces, checked));
}

/// Render the lines [`print_replaces`] prints, or nothing when no object is
/// replaced.
pub fn render_replaces(replaces: &[Replaced], checked: bool) -> String {
    use std::fmt::Write;
    let mut out = String::new();
    for replaced in replaces {
        let _ = writeln!(out, "  {} {}", output::yellow("↻"), replace_line(replaced));
    }
    if checked && !replaces.is_empty() {
        let _ = writeln!(out, "    {}", output::dim(TEMPORARY_NAME_NOTE));
    }
    out
}

/// What a reader has to know about data that moves to a newer version.
const DATA_UPGRADE_NOTE: &str = "After the new version has run, the old version may not be able to use this data. Kix does not back up data. If you may need to go back, take a backup first.";

/// What a reader has to know about a build that names no data version for an
/// object that has one.
const UNNAMED_VERSION_NOTE: &str = "If this build runs an older version, that version may refuse this data, fail to start on it, or damage it. Kix does not back up data and cannot undo this.";

/// A list of objects whose data may move to another version, with its title
/// and what the reader has to know.
struct DataVersionSection {
    title: &'static str,
    lines: Vec<String>,
    note: &'static str,
}

/// Return the sections that `changes` fill: the objects that reach a newer
/// version, then the ones whose build names none.
fn data_version_sections(changes: &[DataVersionChange]) -> Vec<DataVersionSection> {
    let mut newer = Vec::new();
    let mut unnamed = Vec::new();
    for c in changes {
        let versions = match (&c.from, &c.to) {
            (Some(from), Some(to)) => format!("{from} -> {to}"),
            (None, Some(to)) => format!("{to} (earlier version not recorded)"),
            (from, None) => format!(
                "{} -> (no version in this build)",
                from.as_deref().unwrap_or_default()
            ),
        };
        let line = format!("{}: {} {versions}", c.instance, c.resource);
        let line = output::printable(&line);
        if c.to.is_some() {
            newer.push(line);
        } else {
            unnamed.push(line);
        }
    }
    let mut out = vec![
        DataVersionSection {
            title: "Stored data may move to a newer version",
            lines: newer,
            note: DATA_UPGRADE_NOTE,
        },
        DataVersionSection {
            title: "Stored data may go back to an older version",
            lines: unnamed,
            note: UNNAMED_VERSION_NOTE,
        },
    ];
    out.retain(|s| !s.lines.is_empty());
    out
}

/// Render the sections that list the objects whose data may move to another
/// version. Empty when there are none.
pub fn render_data_version_changes(changes: &[DataVersionChange]) -> String {
    use std::fmt::Write;
    let mut out = String::new();
    for s in data_version_sections(changes) {
        let _ = writeln!(out, "{} ({}):", output::yellow(s.title), s.lines.len());
        for line in &s.lines {
            let _ = writeln!(out, "    {line}");
        }
        let _ = writeln!(out, "  {}", s.note);
    }
    out
}

/// What the dry run did not check of an object the deploy replaces.
pub const TEMPORARY_NAME_NOTE: &str = "The dry run checked each replacement under a temporary `*-kix-dry-run-*` name while the old object remained on the cluster, so it could not check rules or conflicts on the real name. Any dry-run error below shows that temporary name. If Kubernetes rejected the new object only because the old one still exists (for example, at a ResourceQuota limit), delete the old object with `kubectl delete` first.";

/// Return the line that says an object is replaced, and what goes with it.
pub fn replace_line(replaced: &Replaced) -> String {
    use kix::manifest::fixed::Owned;
    let owned = match replaced.owned {
        Owned::None => "",
        Owned::Deleted => " Its pods are deleted before the new object is created.",
        Owned::Kept => {
            " Its pods and volume claims stay on the cluster for the new object to adopt."
        }
    };
    let claims = if replaced.claims_unchanged {
        " Existing volume claims keep their current settings; the new settings apply only to claims created later."
    } else {
        ""
    };
    let data = if replaced.loses_data {
        " Replacing it deletes its stored data."
    } else {
        ""
    };
    let unchecked = if replaced.held_fields.is_empty() {
        String::new()
    } else {
        format!(
            " The dry-run check before deletion omits {}, which Kubernetes validates after Kix deletes the old object.",
            replaced.held_fields.join(", ")
        )
    };
    format!(
        "{} will be deleted and recreated because {} cannot change in place.{owned}{claims}{data}{unchecked}",
        replaced.resource,
        replaced.fields.join(", "),
    )
}

/// Return what a deploy prints beside an object it replaced for `fields`.
pub fn replaced_note(fields: &[String], claims_unchanged: bool) -> String {
    let claims = if claims_unchanged {
        "; existing volume claims unchanged"
    } else {
        ""
    };
    format!("replaced ({} changed{claims})", fields.join(", "))
}

/// Print the Jobs under `kix.run/rerun` that `plan` deletes and recreates so
/// they run again for one of `reasons`, grouped by the reason.
pub fn print_reruns(plan: &DeployPlan, reasons: &[RerunReason]) {
    output::progress_text(&render_reruns(plan, reasons));
}

/// Render the lines [`print_reruns`] prints.
fn render_reruns(plan: &DeployPlan, reasons: &[RerunReason]) -> String {
    let mut out = String::new();
    for (reason, why) in [
        (RerunReason::Changed, "changed their own content"),
        (RerunReason::LastRunFailed, "failed on their last run"),
    ] {
        if !reasons.contains(&reason) {
            continue;
        }
        let jobs: Vec<String> = plan
            .nodes()
            .iter()
            .filter_map(|n| match (&n.action, &n.id) {
                (ChangeAction::Replace(_, r), NodeId::Resource(rid))
                    if r.rerun() == Some(reason) =>
                {
                    Some(rid.to_string())
                }
                _ => None,
            })
            .collect();
        if !jobs.is_empty() {
            out.push_str(&format!(
                "  {} {} Job(s) with {} {why} and will be deleted and recreated so they run again: {}\n",
                output::yellow("↻"),
                jobs.len(),
                kix::manifest::keys::RERUN,
                jobs.join(", "),
            ));
        }
    }
    out
}

/// Print plan summary line.
/// Render the one-line summary of a plan. `diff` compares the new build with
/// the deployed one. `reapplied` counts the unchanged objects the deploy
/// writes again: what a stopped deploy left, objects the cluster lost, and
/// everything under `--reconcile`. The diff shows none of them, so the
/// summary counts them itself and agrees with the plan's `Objects:` line.
pub fn render_plan_summary(diff: &PackageDiff, reapplied: usize) -> String {
    let updated = diff.changed.len();
    let added = diff.added.len();
    let removed = diff.removed.len();

    let totals = diff.resource_totals();

    let mut parts = Vec::new();
    if updated > 0 {
        let s = format!("{updated} updated");
        parts.push(output::yellow(&s).into_owned());
    }
    if added > 0 {
        let s = format!("{added} added");
        parts.push(output::green(&s).into_owned());
    }
    if removed > 0 {
        let s = format!("{removed} removed");
        parts.push(output::red(&s).into_owned());
    }
    if diff.unchanged > 0 {
        let s = format!("{} unchanged", diff.unchanged);
        parts.push(output::dim(&s).into_owned());
    }
    if diff.cluster_level.is_some() {
        let s = if parts.is_empty() {
            "cluster-level changes"
        } else {
            "plus cluster-level changes"
        };
        parts.push(output::yellow(s).into_owned());
    }
    if reapplied > 0 {
        let s = format!("{reapplied} unchanged object(s) reapplied");
        parts.push(output::yellow(&s).into_owned());
    }
    if !diff.replaces.is_empty() {
        let s = format!("{} object(s) replaced", diff.replaces.len());
        parts.push(output::yellow(&s).into_owned());
    }
    let writes_objects = updated + added + removed + reapplied > 0 || diff.cluster_level.is_some();
    if !writes_objects && diff.activation.is_some() {
        let s = "only the deployment record changes";
        parts.push(output::dim(s).into_owned());
    }

    if parts.is_empty() {
        return format!("\n  {}", output::green("Everything up to date."));
    }
    let mut out = format!("\n  Plan: {}", parts.join(", "));
    if totals.any() {
        let kept = if totals.kept > 0 {
            format!(", {} kept", totals.kept)
        } else {
            String::new()
        };
        let res_line = format!(
            "  Resources: {} changed in content{kept}, {} tracking annotation only (no spec change or restart)",
            totals.real_content, totals.dep_affected,
        );
        out.push('\n');
        out.push_str(&output::dim(&res_line));
    }
    out
}

enum PlanEntry<'a> {
    Added(&'a str, &'a PackageInfo),
    Removed(&'a str, &'a PackageInfo),
    Changed(&'a str, &'a PackageChangeDiff),
}

/// Split "namespace/name" key into (namespace, name).
fn split_key(key: &str) -> (String, &str) {
    if let Some(idx) = key.find('/') {
        (key[..idx].to_string(), &key[idx + 1..])
    } else {
        ("_cluster".to_string(), key)
    }
}

#[cfg(test)]
mod render_tests {
    use super::*;
    use kix::eval::store_graph::StoreGraph;
    use kix::plan::document::{Detail, Packages};
    use kix::plan::fixtures::*;
    use kix::plan::{ManifestIndex, diff_graphs};
    use serde_json::{Value, json};

    /// Under `--prune-first` the package diff says the orphans go before
    /// the apply, so it agrees with the run.
    #[test]
    fn prune_first_orphans_go_before_the_apply() {
        let flags = |prune_first| PlanFlags {
            prune: PrunePolicy::Delete,
            reconcile: false,
            force_conflicts: false,
            accept_migrations: false,
            operator_removed: false,
            prune_first,
            only: Vec::new(),
        };
        assert_eq!(
            orphans_fate(&flags(true), true, "c"),
            "to be deleted before the apply (`--prune-first`)"
        );
        assert!(
            orphans_fate(&flags(true), false, "c").starts_with("to be deleted before the apply")
        );
        assert_eq!(
            orphans_fate(&flags(false), true, "c"),
            "to be deleted after the apply (`--prune`)"
        );
    }

    /// Serialize the `packages` section of the plan document for `diff`.
    fn packages_json(diff: &PackageDiff, detail: Detail) -> Value {
        serde_json::to_value(Packages::of(diff, detail)).expect("packages serialize")
    }

    #[test]
    fn a_kept_kind_that_left_the_build_is_not_shown_as_a_deletion() {
        let mut old = baseline();
        old.push(crd("widgets.example.com", ("app", "web"), &h("crd")));
        let new_graph = StoreGraph::synthesize(&baseline(), &StoreGraph::empty("c"));
        let old_graph = StoreGraph::synthesize(&old, &new_graph);
        let text = render_package_plan(&diff_graphs(&old_graph, &new_graph), true);
        assert!(text.contains("~ web 1.0.0 (1 kept)"), "{text}");
        assert!(
            text.contains(
                "! CustomResourceDefinition.apiextensions.k8s.io/widgets.example.com (kept; never deleted automatically)"
            ),
            "{text}"
        );
        assert!(!text.contains("- CustomResourceDefinition"), "{text}");
    }

    /// The cluster-level group has no version, so its Markdown summary
    /// shows none.
    #[test]
    fn markdown_cluster_level_summary_has_no_version() {
        let change = PackageChangeDiff {
            key: CLUSTER_LEVEL_KEY.to_string(),
            old_version: None,
            new_version: None,
            resource_diffs: Vec::new(),
            dep_affected_resources: vec![ResourceId::new("", "Namespace", "", "app")],
            added_resources: Vec::new(),
            removed_resources: Vec::new(),
            kept_on_cluster: Vec::new(),
        };
        let mut out = String::new();
        render_change_markdown(&mut out, &change);
        assert!(
            out.contains("<summary><code>_cluster</code> (1 tracking annotation only)</summary>"),
            "{out}"
        );
    }

    /// `kix diff` renders the same removal the same way in every format.
    #[test]
    fn diff_renderers_list_a_kept_kind_apart_from_removals() {
        let mut old = baseline();
        old.push(crd("widgets.example.com", ("app", "web"), &h("crd")));
        let d = diff_of(&old, &baseline());

        let text = render_package_plan(&d, true);
        assert!(text.contains("(1 kept)"), "{text}");
        assert!(!text.contains("- CustomResourceDefinition"), "{text}");

        let md = render_package_diff_markdown(&d);
        assert!(md.contains("(1 kept)"), "{md}");
        assert!(!md.contains("**Removed resources:**"), "{md}");
        assert!(
            md.contains("**Left the build, never deleted automatically:**\n\n- `CustomResourceDefinition.apiextensions.k8s.io/widgets.example.com`"),
            "{md}"
        );

        let json = packages_json(&d, Detail::Plain);
        let web = &json["changed"][0];
        assert_eq!(web["removed_resources"], json!([]));
        assert_eq!(
            web["kept_resources"],
            json!(["CustomResourceDefinition.apiextensions.k8s.io/widgets.example.com"])
        );
    }

    /// A removed package lists the protected resources it leaves behind
    /// apart from the ones it removes.
    #[test]
    fn a_removed_package_lists_its_kept_resources() {
        let mut old = baseline();
        old.push(crd("widgets.example.com", ("app", "web"), &h("crd")));
        let new = vec![
            record("c-old", &h("rec1")),
            cluster_level("Namespace", "app", &h("ns"), json!({})),
        ];
        let new_graph = StoreGraph::synthesize(&new, &StoreGraph::empty("c"));
        let old_graph = StoreGraph::synthesize(&old, &new_graph);
        {
            let d = diff_graphs(&old_graph, &new_graph);
            assert_eq!(d.removed.len(), 1);
            let removed = d.removed[0].resource_count - 1;
            let text = render_package_plan(&d, true);
            assert!(
                text.contains(&format!("- web 1.0.0 ({removed} removed, 1 kept)")),
                "{text}"
            );
            assert!(
                text.contains("! CustomResourceDefinition.apiextensions.k8s.io/widgets.example.com (kept; never deleted automatically)"),
                "{text}"
            );
            let md = render_package_diff_markdown(&d);
            assert!(
                md.contains(&format!(
                    "({removed} removed, 1 kept)\n  - kept, never deleted automatically: `CustomResourceDefinition.apiextensions.k8s.io/widgets.example.com`"
                )),
                "{md}"
            );
            let json = packages_json(&d, Detail::Plain);
            assert_eq!(
                json["removed"][0]["kept_resources"],
                json!(["CustomResourceDefinition.apiextensions.k8s.io/widgets.example.com"])
            );
            assert_eq!(json["removed"][0]["resources"], json!(removed + 1));
        }
    }

    /// A kept resource counts as kept in the resource totals, not as a real
    /// content change.
    #[test]
    fn resource_totals_count_a_kept_resource_once() {
        let mut old = baseline();
        old.push(crd("widgets.example.com", ("app", "web"), &h("crd")));
        let mut new = baseline();
        new.remove(3);
        let d = diff_of(&old, &new);
        let totals = d.resource_totals();
        assert_eq!((totals.real_content, totals.kept), (1, 1));
        let md = render_package_diff_markdown(&d);
        assert!(
            md.contains(
                "**Resources:** 1 changed in content, 1 kept (never deleted automatically),"
            ),
            "{md}"
        );
    }

    #[test]
    fn a_prunable_resource_that_left_the_build_is_a_deletion() {
        let mut new = baseline();
        new.remove(3);
        let new_graph = StoreGraph::synthesize(&new, &StoreGraph::empty("c"));
        let old_graph = StoreGraph::synthesize(&baseline(), &new_graph);
        let text = render_package_plan(&diff_graphs(&old_graph, &new_graph), true);
        assert!(text.contains("~ web 1.0.0 (1 removed)"), "{text}");
        assert!(text.contains("- ConfigMap/web@app"), "{text}");
    }

    #[test]
    fn renderers_carry_the_new_sections() {
        let mut new = baseline();
        new[0] = record("c-new", &h("rec2"));
        new[1] = cluster_level("Namespace", "app", &h("ns2"), json!({"finalizers": ["x"]}));
        let d = diff_of(&baseline(), &new);

        let json = packages_json(&d, Detail::Plain);
        assert_eq!(json["cluster_level"]["key"], json!(CLUSTER_LEVEL_KEY));
        assert_eq!(json["activation"]["old"], json!("c-old"));
        assert_eq!(json["activation"]["new"], json!("c-new"));

        let md = render_package_diff_markdown(&d);
        assert!(md.contains("#### Cluster-level resources"), "{md}");
        assert!(
            md.contains("**Deployment record:** `c-old` → `c-new`"),
            "{md}"
        );
    }

    /// An object of another API group with kind Secret is not a Kubernetes
    /// Secret: its values show in the field changes, the manifests, and
    /// the text plan.
    #[test]
    fn a_custom_resource_named_secret_shows_its_values() {
        let custom = |hash: &str, value: &str| {
            let mut v = web_resource("Secret", hash, json!({"data": {"password": value}}));
            v["apiVersion"] = json!("x.example/v1");
            v
        };
        let mut old = baseline();
        old.push(custom(&h("s1"), "old-value"));
        let mut new = baseline();
        new.push(custom(&h("s2"), "new-value"));
        let (old_graph, new_graph) = graphs_of(&old, &new);
        let d = diff_graphs(&old_graph, &new_graph);
        let manifests = ManifestIndex::new(&old_graph, &new_graph);
        for shown in [
            packages_json(&d, Detail::Fields).to_string(),
            packages_json(&d, Detail::Manifests(&manifests)).to_string(),
            render_package_plan(&d, true),
        ] {
            assert!(
                shown.contains("old-value") && shown.contains("new-value"),
                "{shown}"
            );
        }
    }

    /// A deploy's plan counts a Namespace orphan as kept, not as an orphan.
    #[test]
    fn plan_orphans_list_a_namespace_as_kept() {
        let orphans = [
            ResourceId {
                group: String::new(),
                kind: "ConfigMap".into(),
                name: "old".into(),
                namespace: "app".into(),
            },
            ResourceId {
                group: String::new(),
                kind: "Namespace".into(),
                name: "gone".into(),
                namespace: kix::manifest::types::CLUSTER_SCOPED.into(),
            },
        ];
        let text = render_plan_orphans(
            &orphans,
            &HashSet::new(),
            &KeptWhenRemoved::default(),
            &HashMap::new(),
            "to be deleted after the apply (`--prune`)",
            PrunePolicy::Delete,
            false,
        );
        assert!(
            text.contains("1 object(s) left the build, to be deleted after the apply (`--prune`):"),
            "{text}"
        );
        assert!(text.contains("- ConfigMap/old@app"), "{text}");
        assert!(!text.contains("- Namespace"), "{text}");
        assert!(text.contains("! Namespace/gone"), "{text}");
    }

    /// A prune marks each object that holds data, marks each custom resource
    /// that does not say in other words, and counts both.
    #[test]
    fn plan_orphans_mark_the_objects_that_hold_data() {
        let pvc = ResourceId::new("", "PersistentVolumeClaim", "db", "data");
        let config = ResourceId::new("", "ConfigMap", "db", "settings");
        let rule = ResourceId::new("monitoring.coreos.com", "PrometheusRule", "db", "alerts");
        let fate = "to be deleted after the apply (`--prune`)";
        let text = render_plan_orphans(
            &[config.clone(), pvc.clone()],
            &HashSet::new(),
            &KeptWhenRemoved::default(),
            &HashMap::from([(pvc.clone(), DataHeld::Yes)]),
            fate,
            PrunePolicy::Delete,
            false,
        );
        assert!(
            text.contains(
                "2 object(s) left the build (1 holds data), to be deleted after the apply (`--prune`):\n    \
                 - ConfigMap/settings@db\n    \
                 - PersistentVolumeClaim/data@db  (holds data)\n"
            ),
            "{text}"
        );
        let text = render_plan_orphans(
            &[config, pvc.clone(), rule.clone()],
            &HashSet::new(),
            &KeptWhenRemoved::default(),
            &HashMap::from([(pvc, DataHeld::Yes), (rule, DataHeld::NotDeclared)]),
            fate,
            PrunePolicy::Delete,
            false,
        );
        assert!(
            text.contains(
                "3 object(s) left the build (1 holds data, 1 may hold data), to be deleted after the apply (`--prune`):\n    \
                 - ConfigMap/settings@db\n    \
                 - PersistentVolumeClaim/data@db  (holds data)\n    \
                 - PrometheusRule.monitoring.coreos.com/alerts@db  (may hold data: not declared)\n"
            ),
            "{text}"
        );
    }

    /// Import markers an older Kix applied get one line after the other
    /// orphans, which stay listed one by one, and `-v` lists the markers.
    #[test]
    fn plan_orphans_group_import_markers_on_one_line() {
        let config = ResourceId::new("", "ConfigMap", "app", "old");
        let marker = |name: &str| {
            ResourceId::new(
                kix::manifest::keys::GROUP,
                "PackageInstance",
                kix::manifest::types::CLUSTER_SCOPED,
                name,
            )
        };
        let orphans = [config, marker("crd-ref-a"), marker("secret-ref-b")];
        let markers: HashSet<ResourceId> = orphans[1..].iter().cloned().collect();
        let fate = kept_orphans_fate("c");
        let text = render_plan_orphans(
            &orphans,
            &markers,
            &KeptWhenRemoved::default(),
            &HashMap::new(),
            &fate,
            PrunePolicy::WarnOnly,
            false,
        );
        assert!(
            text.contains("1 object(s) left the build, still on the cluster (run `kix gc c` to delete them):\n    - ConfigMap/old@app\n"),
            "{text}"
        );
        assert!(
            text.contains(
                "2 unused import marker(s) from an earlier version of Kix, still on the \
                 cluster (run `kix gc c` to delete them). Your imported resources are \
                 unaffected; Kix no longer creates marker objects for them. Run with `-v` to list them."
            ),
            "{text}"
        );
        assert!(!text.contains("crd-ref-a"), "{text}");
        let listed = render_plan_orphans(
            &orphans,
            &markers,
            &KeptWhenRemoved::default(),
            &HashMap::new(),
            &fate,
            PrunePolicy::WarnOnly,
            true,
        );
        assert!(
            listed.contains("no longer creates marker objects for them:\n"),
            "{listed}"
        );
        assert!(listed.contains("crd-ref-a"), "{listed}");
        assert!(listed.contains("secret-ref-b"), "{listed}");
    }

    /// A prune names each import marker it deletes, without `-v`.
    #[test]
    fn plan_orphans_list_import_markers_a_prune_deletes() {
        let marker = ResourceId::new(
            kix::manifest::keys::GROUP,
            "PackageInstance",
            kix::manifest::types::CLUSTER_SCOPED,
            "crd-ref-a",
        );
        let markers = HashSet::from([marker.clone()]);
        let text = render_plan_orphans(
            std::slice::from_ref(&marker),
            &markers,
            &KeptWhenRemoved::default(),
            &HashMap::new(),
            "to be deleted after the apply (`--prune`)",
            PrunePolicy::Delete,
            false,
        );
        assert!(
            text.contains("1 unused import marker(s) from an earlier version of Kix, to be deleted after the apply (`--prune`)."),
            "{text}"
        );
        assert!(text.contains("crd-ref-a"), "{text}");
        assert!(!text.contains("`-v`"), "{text}");
    }
}

#[cfg(test)]
mod never_pruned_tests {
    use super::*;

    /// A full scan may keep a Namespace that was never in this cluster's
    /// build, so only a list of objects that left the build says they did.
    #[test]
    fn only_objects_that_left_the_build_are_said_to_have_left_it() {
        let ns = ResourceId {
            group: String::new(),
            kind: "Namespace".into(),
            namespace: kix::manifest::types::CLUSTER_SCOPED.into(),
            name: "second".into(),
        };
        let left = render_never_pruned(
            std::slice::from_ref(&ns),
            &KeptWhenRemoved::default(),
            KeptFrom::LeftTheBuild,
        );
        assert!(
            left.contains("1 left the build, never deleted automatically"),
            "{left}"
        );
        let scan = render_never_pruned(
            std::slice::from_ref(&ns),
            &KeptWhenRemoved::default(),
            KeptFrom::FullScan,
        );
        assert!(
            scan.contains("(1 object, never deleted automatically)"),
            "{scan}"
        );
        assert!(!scan.contains("left the build"), "{scan}");
    }

    fn diff(unchanged: usize, new_record: bool) -> PackageDiff {
        PackageDiff {
            added: Vec::new(),
            removed: Vec::new(),
            changed: Vec::new(),
            unchanged,
            cluster_level: None,
            activation: new_record.then(|| kix::plan::RecordChange {
                old: Some("c-old".into()),
                new: Some("c-new".into()),
            }),
            labelled: false,
            labels: Default::default(),
            shown: Default::default(),
            replaces: Vec::new(),
            data_version_changes: Vec::new(),
        }
    }

    fn replaced(owned: kix::manifest::fixed::Owned) -> Replaced {
        Replaced {
            resource: "StatefulSet/db@app".into(),
            fields: vec!["spec.selector".into()],
            owned,
            loses_data: false,
            claims_unchanged: false,
            held_fields: Vec::new(),
        }
    }

    /// The line says what happens to pods and claims only for a kind that
    /// owns them, so a Service or a RoleBinding gets no such sentence.
    #[test]
    fn the_replace_line_words_owned_objects_from_the_record() {
        use kix::manifest::fixed::Owned;
        let line = |r: &Replaced| replace_line(r);
        let none = line(&replaced(Owned::None));
        assert_eq!(
            none,
            "StatefulSet/db@app will be deleted and recreated because spec.selector cannot change in place."
        );
        let deleted = line(&replaced(Owned::Deleted));
        assert!(
            deleted.ends_with(" Its pods are deleted before the new object is created."),
            "{deleted}"
        );
        let kept = line(&replaced(Owned::Kept));
        assert!(
            kept.ends_with(
                " Its pods and volume claims stay on the cluster for the new object to adopt."
            ),
            "{kept}"
        );
        assert!(!kept.contains("deleted before"), "{kept}");
    }

    /// A changed claim template says that the claims that exist stay as they
    /// are, and a replace that loses data says so last.
    #[test]
    fn the_replace_line_names_unchanged_claims_and_lost_data() {
        use kix::manifest::fixed::Owned;
        let claims = Replaced {
            fields: vec!["spec.volumeClaimTemplates".into()],
            claims_unchanged: true,
            ..replaced(Owned::Kept)
        };
        let line = replace_line(&claims);
        assert!(
            line.contains("Existing volume claims keep their current settings;"),
            "{line}"
        );
        assert_eq!(
            replaced_note(&claims.fields, true),
            "replaced (spec.volumeClaimTemplates changed; existing volume claims unchanged)"
        );
        assert_eq!(
            replaced_note(&claims.fields, false),
            "replaced (spec.volumeClaimTemplates changed)"
        );
        let loses = Replaced {
            loses_data: true,
            ..replaced(Owned::Deleted)
        };
        assert!(replace_line(&loses).ends_with(" Replacing it deletes its stored data."));
    }

    /// A replace whose check left out fields the old object holds names
    /// them, so the reader knows the create can still be refused for them.
    #[test]
    fn the_replace_line_names_the_fields_the_check_left_out() {
        use kix::manifest::fixed::Owned;
        let service = Replaced {
            resource: "Service/web@app".into(),
            fields: vec!["spec.clusterIP".into()],
            held_fields: vec!["spec.ports.*.nodePort".into()],
            ..replaced(Owned::None)
        };
        assert!(
            replace_line(&service).ends_with(
                " The dry-run check before deletion omits spec.ports.*.nodePort, which Kubernetes validates after Kix deletes the old object."
            ),
            "{}",
            replace_line(&service)
        );
        assert!(!replace_line(&replaced(Owned::None)).contains("omits"));
    }

    /// The plan a deploy prints before it asks to go on lists each replace
    /// in the text that `-q` does not silence.
    #[test]
    fn the_plan_before_the_prompt_lists_each_replace() {
        use kix::manifest::fixed::Owned;
        let mut with = diff(0, false);
        with.replaces = vec![replaced(Owned::Deleted)];
        let text = render_checked(&with, 0, "", "", false);
        assert!(
            text.contains(&render_replaces(&with.replaces, true)),
            "{text}"
        );
        assert!(
            text.contains("↻ StatefulSet/db@app will be deleted"),
            "{text}"
        );
    }

    /// The plan a deploy prints before it asks to go on, and the Markdown,
    /// name each object whose data may move to another version, and the
    /// versions that are known.
    #[test]
    fn the_plan_before_the_prompt_lists_data_that_may_move() {
        let change = |from: Option<&str>, to: Option<&str>| DataVersionChange {
            resource: "Deployment/store@app".into(),
            instance: "app/db".into(),
            from: from.map(Into::into),
            to: to.map(Into::into),
        };
        let mut with = diff(0, true);
        with.data_version_changes = vec![
            change(None, Some("2.16.0")),
            change(Some("2.15.5"), Some("2.16.0")),
            change(Some("2.16.0"), None),
        ];
        let text = render_checked(&with, 0, "", "", false);
        let section = "Stored data may move to a newer version (2):
    app/db: Deployment/store@app 2.16.0 (earlier version not recorded)
    app/db: Deployment/store@app 2.15.5 -> 2.16.0
  After the new version has run, the old version may not be able to use this data. Kix does not back up data. If you may need to go back, take a backup first.
Stored data may go back to an older version (1):
    app/db: Deployment/store@app 2.16.0 -> (no version in this build)
  If this build runs an older version, that version may refuse this data, fail to start on it, or damage it. Kix does not back up data and cannot undo this.
";
        assert!(text.contains(section), "{text}");
        let markdown = render_package_diff_markdown(&with);
        assert!(
            markdown.contains(
                "#### :warning: Stored data may move to a newer version (2)\n\n- app/db: Deployment/store@app 2.16.0 (earlier"
            ),
            "{markdown}"
        );
        assert_eq!(render_data_version_changes(&[]), "");
    }

    /// A plan lists each replace, and a plan that a dry run checked says
    /// what the dry run could not check. A plan with none prints nothing.
    #[test]
    fn replaces_are_listed_with_the_dry_run_note_only_when_checked() {
        use kix::manifest::fixed::Owned;
        let one = [replaced(Owned::Deleted)];
        let checked = render_replaces(&one, true);
        assert!(
            checked.starts_with("  ↻ StatefulSet/db@app will be deleted"),
            "{checked}"
        );
        assert!(checked.contains(TEMPORARY_NAME_NOTE), "{checked}");
        assert!(!render_replaces(&one, false).contains(TEMPORARY_NAME_NOTE));
        assert_eq!(render_replaces(&[], true), "");
    }

    /// The summary counts the replaced objects, in the text and in the
    /// Markdown, which also lists them.
    #[test]
    fn the_summary_counts_replaced_objects() {
        use kix::manifest::fixed::Owned;
        let mut d = diff(2, true);
        assert!(!render_plan_summary(&d, 0).contains("replaced"));
        d.replaces = vec![replaced(Owned::Deleted)];
        let text = render_plan_summary(&d, 0);
        assert!(text.contains("1 object(s) replaced"), "{text}");
        let markdown = render_package_diff_markdown(&d);
        assert!(markdown.contains("1 object(s) replaced"), "{markdown}");
        assert!(
            markdown.contains("- ↻ StatefulSet/db@app will be deleted"),
            "{markdown}"
        );
    }

    /// The summary agrees with the plan's `Objects:` line: a new deployment
    /// record and unchanged objects written again are counted, not hidden
    /// behind "unchanged".
    #[test]
    fn the_summary_counts_every_write() {
        let only_record = render_plan_summary(&diff(2, true), 0);
        assert!(only_record.contains("2 unchanged"), "{only_record}");
        assert!(
            only_record.contains("only the deployment record changes"),
            "{only_record}"
        );

        let repair = render_plan_summary(&diff(2, true), 4);
        assert!(
            repair.contains("4 unchanged object(s) reapplied"),
            "{repair}"
        );
        assert!(!repair.contains("only the deployment record"), "{repair}");

        let nothing = render_plan_summary(&diff(2, false), 0);
        assert!(
            nothing.contains("Plan:") && !nothing.contains("record"),
            "{nothing}"
        );
    }
}
