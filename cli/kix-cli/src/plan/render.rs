//! Text and Markdown rendering for the non-package sections of a [`Plan`],
//! as well as saved-plan verification output.
//!
//! While [`super::render_package_plan`] and
//! [`super::render_package_diff_markdown`] render the package diff, this
//! module renders write-path findings (ownership conflicts, admission
//! refusals, prune outcomes, unchecked resources, and object write/delete
//! counts) and three-way drift findings.

use std::borrow::Cow;
use std::fmt::{self, Write};

use crate::output;

use kix::cluster::migrate::DataHeld;
use kix::plan::document::{
    AdmissionRefusal, Adoption, BeingDeleted, Checked, DataAnswer, FieldNotKept, LeftBehind,
    LeftObject, MadeBy, NotCheckedReason, NotKept, ObjectWrite, Plan, PruneControllerState,
    PruneEntry, PruneFate, RefusalReason, UncheckedReason, WriteChange, WriteReason,
};
use kix::plan::origin::ChangeLabel;
use kix::plan::saved::{Comparison, Rule};

/// Return the drift annotation tag for a field change in text output, or an
/// empty string for committed changes.
pub fn label_tag(labels: &[ChangeLabel]) -> String {
    if labels.contains(&ChangeLabel::RevertsDrift) {
        output::yellow("(reverts drift)").into_owned()
    } else if labels.contains(&ChangeLabel::DriftKept) {
        output::dim("(drift; deploy leaves this object alone)").into_owned()
    } else if labels.contains(&ChangeLabel::AppliedByEarlierDeploy) {
        output::dim("(written by an earlier unfinished deploy or rollback)").into_owned()
    } else {
        String::new()
    }
}

/// Return what a delete does to the data of the object `p`, in a sentence:
/// what happens to the data when Kix can tell, and why Kix cannot tell
/// when it does not know whether the object holds data.
fn data_loss_detail(p: &PruneEntry) -> String {
    let Some(data) = &p.data else {
        return String::new();
    };
    let outcome = data.outcome.as_ref().map(|o| o.why.as_str());
    match (data.answer, outcome) {
        (DataAnswer::NotKnown, Some(outcome)) => {
            format!("May hold data because {}. {outcome}", data.why)
        }
        (DataAnswer::NotKnown, None) => format!("May hold data because {}.", data.why),
        (_, Some(outcome)) => outcome.to_string(),
        (_, None) => {
            "Holds data. Kix cannot tell whether deleting it deletes its stored data.".to_string()
        }
    }
}

/// Return each object that loses data in the run, with what happens to the
/// data in a sentence: the prune deletes that delete data, or may
/// ([`Plan::deletes_data`]), then the adopted objects that lose a value
/// ([`Plan::loses_values`]).
fn data_losses(plan: &Plan, form: Form) -> Vec<(String, String)> {
    let deletes = plan.deletes_data();
    let deleted = deletes
        .iter()
        .map(|p| (p.resource.clone(), data_loss_detail(p)));
    let adopted = plan.loses_values().into_iter().map(|a| {
        let lost = a.lost_values();
        let paths: Vec<String> = lost
            .iter()
            .map(|f| form.code(&kix::text::printable(&f.path)))
            .collect();
        let (value, lost) = if lost.len() == 1 {
            ("value", "the value is lost")
        } else {
            ("values", "the values are lost")
        };
        let object = kix::text::printable(&a.resource_id().to_string());
        let detail = format!(
            "Takes the object over and deletes the {value} of {}, which the build does not set. If there is no other copy, {lost}.",
            paths.join(", ")
        );
        (object, detail)
    });
    deleted.chain(adopted).collect()
}

/// Render the objects that lose data in the run ([`data_losses`]). Every
/// text view of a plan starts with this section, so a reader who stops
/// early still sees it. Empty when there are none.
pub fn render_data_loss(plan: &Plan) -> String {
    written(|out| {
        let losses = data_losses(plan, Form::Text);
        if losses.is_empty() {
            return Ok(());
        }
        writeln!(
            out,
            "{} ({}):",
            output::bold(&output::red("This deploy deletes data")),
            losses.len()
        )?;
        let width = losses.iter().map(|(object, _)| object.len()).max();
        let width = width.unwrap_or(0);
        for (object, detail) in &losses {
            writeln!(out, "  {} {object:width$}  {detail}", output::red("×"))?;
        }
        Ok(())
    })
}

/// Render the section [`render_data_loss`] prints, in Markdown.
pub fn render_data_loss_markdown(plan: &Plan) -> String {
    written(|out| {
        let losses = data_losses(plan, Form::Markdown);
        if losses.is_empty() {
            return Ok(());
        }
        writeln!(
            out,
            "#### :warning: This deploy deletes data ({})",
            losses.len()
        )?;
        writeln!(out)?;
        for (object, detail) in &losses {
            writeln!(out, "- `{object}`: {detail}")?;
        }
        writeln!(out)
    })
}

/// Return the line a deploy or rollback prints right before it asks to go
/// on, or logs when it does not ask: the objects that lose data
/// ([`data_losses`]). `noun` names the run, such as "deploy". `None` when
/// none does.
pub fn data_loss_reminder(plan: &Plan, noun: &str) -> Option<String> {
    let losses = data_losses(plan, Form::Text);
    if losses.is_empty() {
        return None;
    }
    let names: Vec<String> = losses.into_iter().map(|(object, _)| object).collect();
    Some(format!("This {noun} deletes data: {}.", names.join(", ")))
}

/// Return the line a deploy or rollback prints right before it asks to go
/// on, or logs when it does not ask, when the run raises the minor of Kix
/// recorded on the cluster ([`Plan::raises_kix`]). `noun` names the run,
/// such as "deploy".
pub fn kix_raise_reminder(plan: &Plan, noun: &str) -> Option<String> {
    let raise = plan.raises_kix.as_ref()?;
    Some(format!(
        "After this {noun}, Kix versions older than {minor} can no longer deploy, roll back, or garbage-collect cluster {cluster}.",
        minor = raise.oldest_allowed,
        cluster = plan.cluster,
    ))
}

/// Return the date part of an RFC 3339 time, or `None` when it does not
/// parse.
fn date_of(at: &str) -> Option<String> {
    chrono::DateTime::parse_from_rfc3339(at)
        .ok()
        .map(|t| t.format("%Y-%m-%d").to_string())
}

/// Render the section that says a run of the plan raises the minor of Kix
/// recorded on the cluster, for the text view of `kix plan`, `kix deploy`,
/// and `kix rollback`. `noun` names the run, such as "deploy". Empty when
/// the run raises nothing.
pub fn render_kix_raise(plan: &Plan, noun: &str) -> String {
    written(|out| write_kix_raise(out, plan, noun, Form::Text))
}

/// Write that a run of the plan raises the minor of Kix recorded on the
/// cluster, and what that stops older Kix from doing. Writes nothing when
/// it raises nothing.
fn write_kix_raise(out: &mut String, plan: &Plan, noun: &str, form: Form) -> fmt::Result {
    let Some(raise) = &plan.raises_kix else {
        return Ok(());
    };
    let cluster = &plan.cluster;
    let minor = &raise.oldest_allowed;
    let when = raise
        .last_deployed_at
        .as_deref()
        .and_then(date_of)
        .map(|d| format!(" on {d}"))
        .unwrap_or_default();
    let first = format!(
        "Cluster {cluster} was last deployed with Kix {last}{when}, and this is Kix {running}.",
        last = raise.last,
        running = raise.running,
    );
    let then = format!(
        "After this {noun}, Kix versions older than {minor} can no longer deploy, roll back, or garbage-collect cluster {cluster}. \
         Upgrade Kix to {minor} or newer in CI, the Kix operator, and anywhere else that deploys this cluster."
    );
    if form == Form::Markdown {
        writeln!(
            out,
            "#### :warning: This {noun} raises the cluster's minimum Kix version to {minor}"
        )?;
        writeln!(out)?;
        writeln!(out, "{first} {then}")?;
        return writeln!(out);
    }
    writeln!(out)?;
    writeln!(out, "{} {first}", output::yellow("Kix version:"))?;
    writeln!(out, "  {then}")
}

/// Render the text plan sections that follow the package diff.
pub fn render_text(plan: &Plan) -> String {
    written(|out| {
        write_sections(out, plan, Form::Text)?;
        write_not_checked(out, plan)?;
        write_objects(out, plan)?;
        write_metadata_rewrites(out, plan, Form::Text)?;
        write_left_alone(out, plan, Form::Text)
    })
}

/// Write how many objects the deploy moves to this version of Kix's
/// bookkeeping. Writes nothing when there are none.
fn write_metadata_rewrites(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let n = plan.metadata_rewrites;
    if n == 0 {
        return Ok(());
    }
    let objects = if n == 1 {
        "1 object".to_string()
    } else {
        format!("{n} objects")
    };
    let line = format!(
        "This deploy also rewrites the metadata of {objects} once: it renames field manager `kix` to `kix/{cluster}` and removes retired annotations such as `{identity}` and `{activations}`. Controllers that copy annotations onto Pods may restart those Pods once.",
        cluster = plan.cluster,
        identity = kix::manifest::keys::IDENTITY_HASH,
        activations = kix::manifest::keys::ACTIVATIONS,
    );
    match form {
        Form::Text => writeln!(out, "\n{} {line}", output::yellow("Upgrade:")),
        Form::Markdown => writeln!(out, "> {line}\n"),
    }
}

/// Write which instances a plan made with `--only` applies in full, named
/// and needed by the named ones, and how many objects of the build that
/// differ from the current deploy record it leaves out. Writes nothing for
/// a plan of the whole build.
fn write_left_alone(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let (Some(left), Some(flags)) = (&plan.left_alone, &plan.flags) else {
        return Ok(());
    };
    let rest = format!("`kix deploy {}`", plan.cluster);
    let mut lines = vec![only_instances(
        flags.only.as_slice(),
        &plan.only_needed,
        &|s| form.code(s),
    )];
    lines.push(match left.total() {
        0 => format!(
            "No other resources differ from the active deployment. The active deployment record stays unchanged until you run {rest}."
        ),
        1 => format!(
            "1 other resource change is outside this deploy ({} to create or update, {} removed from the build). Earlier `--only` runs may already have applied it. Run {rest} to deploy the full build.",
            left.writes, left.orphans
        ),
        n => format!(
            "{n} other resource changes are outside this deploy ({} to create or update, {} removed from the build). Earlier `--only` runs may already have applied some of them. Run {rest} to deploy the full build.",
            left.writes, left.orphans
        ),
    });
    match form {
        Form::Text => writeln!(
            out,
            "\n{} {}\n  {}",
            output::yellow("Only:"),
            lines[0],
            lines[1]
        ),
        Form::Markdown => writeln!(out, "> {}\n", lines.join(" ")),
    }
}

/// Describe the instances a deploy with `--only` applies in full: those it
/// names, and those they need. `code` formats one instance name.
pub(crate) fn only_instances(
    named: &[String],
    needed: &[String],
    code: &dyn Fn(&str) -> String,
) -> String {
    let list = |names: &[String]| names.iter().map(|n| code(n)).collect::<Vec<_>>().join(", ");
    let count = |n: usize, kind: &str| {
        if n == 1 {
            format!("1 {kind} instance")
        } else {
            format!("{n} {kind} instances")
        }
    };
    let needs = if named.len() + needed.len() == 1 {
        "it needs"
    } else {
        "they need"
    };
    match needed.len() {
        0 => format!(
            "This partial deploy applies {} ({}) in full, along with any non-instance resources {needs}.",
            count(named.len(), "selected"),
            list(named)
        ),
        _ => format!(
            "This partial deploy applies {} ({}) and {} ({}) in full, along with any non-instance resources {needs}.",
            count(named.len(), "selected"),
            list(named),
            count(needed.len(), "required"),
            list(needed)
        ),
    }
}

/// Return the text that `write` writes. Writing to a `String` cannot fail.
fn written(write: impl FnOnce(&mut String) -> fmt::Result) -> String {
    let mut out = String::new();
    write(&mut out).expect("writing to a String cannot fail");
    out
}

/// Write the counts of objects the deploy would write and delete, the plan
/// digest, and the count of unchanged objects written again from earlier
/// builds. An unchanged Job that runs again only if its last run failed is
/// not counted: the Job rerun lines name the ones that will.
fn write_objects(out: &mut String, plan: &Plan) -> fmt::Result {
    let (Some(objects), Some(digest)) = (&plan.objects, &plan.objects_digest) else {
        return Ok(());
    };
    let writes: Vec<_> = objects
        .writes
        .iter()
        .filter(|w| w.change.certain())
        .collect();
    writeln!(out)?;
    writeln!(
        out,
        "{} {} to write, {} to delete {}",
        output::bold("Objects:"),
        writes.len(),
        objects.deletes.len(),
        output::dim(&format!("({digest})")),
    )?;
    let reapplied = writes
        .iter()
        .filter(|w| w.change == WriteChange::Reapplied && w.reason.is_none())
        .count();
    if reapplied > 0 {
        writeln!(
            out,
            "  {} {reapplied} unchanged object(s) reapplied (restores them if they were changed or deleted on the cluster, including by a stopped deploy)",
            output::yellow("↻"),
        )?;
    }
    for line in reason_lines(&writes) {
        writeln!(out, "  {line}")?;
    }
    Ok(())
}

/// Return one line for each reason the plan gives for writes, counting the
/// writes and naming the deployment records behind them.
fn reason_lines(writes: &[&ObjectWrite]) -> Vec<String> {
    let records = |pick: fn(&WriteReason) -> Option<&str>| {
        let mut names: Vec<&str> = writes
            .iter()
            .filter_map(|w| w.reason.as_ref().and_then(pick))
            .collect();
        let count = names.len();
        names.sort();
        names.dedup();
        (count, names.join(", "))
    };
    let count = |pick: fn(&WriteReason) -> bool| {
        writes
            .iter()
            .filter(|w| w.reason.as_ref().is_some_and(pick))
            .count()
    };
    let mut lines = Vec::new();
    let (n, names) = records(|r| match r {
        WriteReason::AppliedByRecord { record } => Some(record),
        _ => None,
    });
    if n > 0 {
        lines.push(format!(
            "{} {n} object(s) were applied by failed or `--only` deployment(s) {names}, so this deploy reapplies them from the current build",
            output::yellow("↻"),
        ));
    }
    let (n, names) = records(|r| match r {
        WriteReason::LeftByDegraded { record } => Some(record),
        _ => None,
    });
    if n > 0 {
        lines.push(format!(
            "{} {n} object(s) were not reached during degraded deployment(s) {names}, so this deploy applies them",
            output::yellow("↻"),
        ));
    }
    let (n, names) = records(|r| match r {
        WriteReason::UnfinishedDeploy { record } => Some(record),
        _ => None,
    });
    if n > 0 {
        lines.push(format!(
            "{} {n} object(s) may have been written by unfinished deployment(s) {names}, so this deploy reapplies them from the current build",
            output::yellow("↻"),
        ));
    }
    let n = count(|r| matches!(r, WriteReason::AppliedHashMissing));
    if n > 0 {
        lines.push(format!(
            "{} {n} unchanged object(s) will be reapplied because Kix has no recorded applied hash for them",
            output::yellow("↻"),
        ));
    }
    let n = count(|r| matches!(r, WriteReason::RevertsDrift { .. }));
    if n > 0 {
        lines.push(format!(
            "{} {n} object(s) changed on the cluster since Kix applied them; this deploy restores the build's values and takes back fields modified by other field managers",
            output::yellow("↺"),
        ));
    }
    let n = count(|r| matches!(r, WriteReason::HeldByOtherCluster { .. }));
    if n > 0 {
        lines.push(format!(
            "{} {n} object(s) share fields with another Kix cluster, so this deploy applies them without force (co-owning matching values and stopping if values conflict)",
            output::yellow("↻"),
        ));
    }
    lines
}

/// Return whether the deploy applies the object of `d` with force, because
/// the plan labels it as reverting drift.
fn takes_back(plan: &Plan, d: &kix::plan::document::DriftChange) -> bool {
    plan.objects.as_ref().is_some_and(|o| {
        o.writes.iter().any(|w| {
            matches!(w.reason, Some(WriteReason::RevertsDrift { .. }))
                && w.resource_id().display_id() == d.resource
        })
    })
}

/// Whether a plan is written for a terminal or as Markdown.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Form {
    Text,
    Markdown,
}

impl Form {
    /// Return `s` in `style` for a terminal, and as it is in Markdown.
    fn paint(self, style: fn(&str) -> Cow<'_, str>, s: &str) -> String {
        match self {
            Form::Text => style(s).into_owned(),
            Form::Markdown => s.to_string(),
        }
    }

    /// Return `s` as it is for a terminal, and as code in Markdown.
    fn code(self, s: &str) -> String {
        match self {
            Form::Text => s.to_string(),
            Form::Markdown => format!("`{}`", s.replace('`', "'")),
        }
    }

    /// Return the word that starts a section on a terminal, where a section
    /// has no heading.
    fn label(self, s: &str) -> &str {
        match self {
            Form::Text => s,
            Form::Markdown => "",
        }
    }
}

/// One object of a plan section: what the plan says of it, and lines that
/// follow below.
struct Entry {
    resource: String,
    detail: String,
    data: DataHeld,
    notes: Vec<String>,
}

impl Entry {
    fn new(resource: &str, detail: String) -> Self {
        Entry {
            resource: resource.to_string(),
            detail,
            data: DataHeld::No,
            notes: Vec::new(),
        }
    }

    fn holding(self, data: DataHeld) -> Self {
        Entry { data, ..self }
    }

    fn with_notes(self, notes: impl IntoIterator<Item = String>) -> Self {
        Entry {
            notes: notes.into_iter().collect(),
            ..self
        }
    }
}

/// Write one section that lists objects. The terminal shows `lead` and then
/// each object after `mark`. Markdown shows `title` as a heading above them.
/// Writes nothing when there are no objects.
fn write_section(
    out: &mut String,
    form: Form,
    title: &str,
    lead: &str,
    mark: &str,
    entries: &[Entry],
) -> fmt::Result {
    if entries.is_empty() {
        return Ok(());
    }
    if form == Form::Text {
        writeln!(out)?;
        writeln!(out, "{lead}")?;
        for e in entries {
            write!(out, "  {mark} {}", e.resource)?;
            if !e.detail.is_empty() {
                write!(out, " {}", e.detail)?;
            }
            writeln!(out, "{}", crate::plan::holds_data_note(e.data))?;
            for note in &e.notes {
                writeln!(out, "      {note}")?;
            }
        }
        return Ok(());
    }
    writeln!(out, "#### {title}")?;
    writeln!(out)?;
    writeln!(out, "{lead}")?;
    writeln!(out)?;
    for e in entries {
        write!(out, "- {}", form.code(&e.resource))?;
        if !e.detail.is_empty() {
            write!(out, ": {}", e.detail)?;
        }
        match crate::plan::data_held(e.data) {
            "" => writeln!(out)?,
            data => writeln!(out, " {data}")?,
        }
        for note in &e.notes {
            writeln!(out, "  - {}", note.replace('\n', " "))?;
        }
    }
    writeln!(out)
}

/// Write a line that stands by itself, such as why a check did not run.
fn write_remark(out: &mut String, form: Form, line: &str) -> fmt::Result {
    writeln!(out, "{}", form.paint(output::dim, line))?;
    if form == Form::Markdown {
        writeln!(out)?;
    }
    Ok(())
}

/// Write a warning as a line of its own.
fn write_warning(out: &mut String, form: Form, warning: &str) -> fmt::Result {
    match form {
        Form::Text => writeln!(out, "{} {}", output::yellow("!"), output::yellow(warning)),
        Form::Markdown => writeln!(out, ":warning: {warning}\n"),
    }
}

/// Write the sections that text and Markdown share. The objects that the dry
/// run did not check are not among them, because Markdown folds them away.
fn write_sections(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    write_stops(out, plan, form)?;
    write_adopts(out, plan, form)?;
    write_being_deleted(out, plan, form)?;
    write_not_kept(out, plan, form)?;
    write_live_values_kept(out, plan, form)?;
    write_drift(out, plan, form)?;
    write_earlier_deploys(out, plan, form)?;
    write_prune_first(out, plan, form)?;
    write_prune(out, plan, form)?;
    write_prune_waits(out, plan, form)?;
    write_left_behind(out, plan, form)
}

/// Write the writes that would stop the deploy, and what to do about a
/// field that another manager owns.
fn write_stops(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let conflicts = plan.conflicts.items().iter().map(|c| {
        let owners = c.owners.iter().map(|o| {
            let fields: Vec<String> = o.fields.iter().map(|f| form.code(f)).collect();
            format!("{} owns {}", form.code(&o.manager), fields.join(", "))
        });
        let advice = format!(
            "{} takes the fields; `ownership.cede` on the resource leaves them to the other manager",
            form.code("--force-conflicts")
        );
        Entry::new(
            &c.resource,
            form.paint(output::red, "field ownership conflict"),
        )
        .with_notes(owners.chain([form.paint(output::dim, &advice)]))
    });
    let refusals = plan.admission.items().iter().map(|r| {
        Entry::new(&r.resource, form.paint(output::red, &refusal_title(r)))
            .with_notes([form.paint(output::dim, &r.message)])
    });
    let prune_refused = plan
        .prune
        .items()
        .iter()
        .filter(|p| p.fate == PruneFate::DeleteRefused)
        .map(|p| {
            Entry::new(&p.resource, form.paint(output::red, "prune delete refused"))
                .with_notes(p.detail.iter().map(|d| form.paint(output::dim, d)))
        });
    let entries: Vec<Entry> = conflicts.chain(refusals).chain(prune_refused).collect();
    let n = entries.len();
    let lead = format!(
        "The deploy would stop on {n} write{}:",
        if n == 1 { "" } else { "s" }
    );
    write_section(
        out,
        form,
        ":x: The deploy would stop on these writes",
        &form.paint(output::red, &lead),
        &output::red("✗"),
        &entries,
    )
}

/// How many field managers an adopted object names.
const MANAGERS_SHOWN: usize = 5;

/// Write the objects the deploy takes over, which no Kix cluster deploys.
fn write_adopts(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let adopts = plan.adopts.items();
    let n = adopts.len();
    let (objects, them) = if n == 1 {
        ("1 object".to_string(), "it")
    } else {
        (format!("{n} objects"), "them")
    };
    let line = format!(
        "{}This deploy adopts {objects} made outside Kix. No Kix cluster deploys {them} now, and this deploy takes {them} over. It removes each field that the tool that installed the object (Helm, `kubectl apply`, Flux, or Argo CD) set and the build does not. These fields are listed below. Fields set by anyone else keep their values.",
        form.label("Adopts: ")
    );
    // A field manager's name is whatever the tool that wrote the object
    // chose: shown as printable text, and only the first few.
    let by = |a: &Adoption| {
        let mut names: Vec<String> = a
            .managers
            .iter()
            .take(MANAGERS_SHOWN)
            .map(|m| form.code(&kix::text::printable(m)))
            .collect();
        if a.managers.len() > MANAGERS_SHOWN {
            names.push(format!("and {} more", a.managers.len() - MANAGERS_SHOWN));
        }
        if names.is_empty() {
            String::new()
        } else {
            form.paint(output::dim, &format!("made by {}", names.join(", ")))
        }
    };
    let entries: Vec<Entry> = adopts
        .iter()
        .map(|a| {
            let removes = a.removes.iter().flatten();
            Entry::new(&kix::text::printable(&a.resource_id().to_string()), by(a)).with_notes(
                removes.map(|f| {
                    let code = |text: &String| form.code(&kix::text::printable(text)).to_string();
                    let set_by: Vec<String> = f.managers.iter().map(code).collect();
                    let path = code(&f.path);
                    let what = if f.defaulted {
                        format!("resets {path} to the Kubernetes default")
                    } else if f.loses_data {
                        format!("deletes the value of {path}")
                    } else {
                        format!("removes {path}")
                    };
                    match set_by.as_slice() {
                        [] => what,
                        _ => format!("{what}, set by {}", set_by.join(", ")),
                    }
                }),
            )
        })
        .collect();
    write_section(
        out,
        form,
        ":inbox_tray: Adopted objects",
        &form.paint(output::yellow, &line),
        &output::yellow("<"),
        &entries,
    )
}

/// Write the objects of the build that are being deleted on the cluster. The
/// deploy waits for each to be gone and then creates it, so this is a
/// warning, not a stop.
fn write_being_deleted(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let one = plan.being_deleted.len() == 1;
    let lead = format!(
        "{} object{} in the build {} being deleted on the cluster. The deploy will wait until {} gone, then recreate {}:",
        plan.being_deleted.len(),
        if one { "" } else { "s" },
        if one { "is" } else { "are" },
        if one { "it is" } else { "they are" },
        if one { "it" } else { "them" },
    );
    let entries: Vec<Entry> = plan
        .being_deleted
        .iter()
        .map(|d| {
            let data = "may hold data: the new object starts empty and keeps none of the old object's data";
            Entry::new(
                &d.resource,
                form.paint(output::dim, &being_deleted_detail(d)),
            )
            .with_notes(d.holds_data.then(|| form.paint(output::yellow, data)))
        })
        .collect();
    write_section(
        out,
        form,
        ":warning: These objects are being deleted on the cluster",
        &form.paint(output::yellow, &lead),
        &output::yellow("↻"),
        &entries,
    )
}

/// Describe what a delete waits for and since when.
fn being_deleted_detail(d: &BeingDeleted) -> String {
    if d.finalizers.is_empty() {
        format!("being deleted since {}", d.since)
    } else {
        format!(
            "being deleted since {}, waiting for {}",
            d.since,
            d.finalizers.join(", ")
        )
    }
}

/// Why Kubernetes can store a field with another value than the build sets.
const WHY_NOT_KEPT: &str = "a CRD's schema drops a field it does not declare, and a mutating admission webhook can change a value; the deploy still applies the object";

/// Write the fields Kubernetes would not keep as the build sets them. The
/// deploy goes on, so this is a warning, not a stop.
fn write_not_kept(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let one = plan.not_kept.len() == 1;
    let lead = format!(
        "Kubernetes would not keep {} field{} as the build sets {}:",
        plan.not_kept.len(),
        if one { "" } else { "s" },
        if one { "it" } else { "them" },
    );
    let mut entries: Vec<Entry> = plan
        .not_kept
        .iter()
        .map(|f| Entry::new(&f.resource, not_kept_detail(f, form)))
        .collect();
    if form == Form::Text
        && let Some(last) = entries.last_mut()
    {
        last.notes.push(form.paint(output::dim, WHY_NOT_KEPT));
    }
    write_section(
        out,
        form,
        ":warning: Kubernetes would not keep these fields",
        &form.paint(output::yellow, &lead),
        &output::yellow("!"),
        &entries,
    )?;
    if form == Form::Markdown && !entries.is_empty() {
        write_remark(out, form, WHY_NOT_KEPT)?;
    }
    Ok(())
}

fn write_live_values_kept(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let n = plan.live_values_kept.len();
    let lead = if n == 1 {
        "1 live value is not in the build. The deploy leaves it on its object:".to_string()
    } else {
        format!("{n} live values are not in the build. The deploy leaves them on their objects:")
    };
    let entries: Vec<Entry> = plan
        .live_values_kept
        .iter()
        .map(|v| Entry::new(&v.resource, form.code(v.path.trim_start_matches("$."))))
        .collect();
    write_section(
        out,
        form,
        "Live values that are not in the build",
        &form.paint(output::yellow, &lead),
        &output::yellow("!"),
        &entries,
    )
}

/// Describe one field Kubernetes would not keep, after its resource.
fn not_kept_detail(f: &FieldNotKept, form: Form) -> String {
    let path = form.code(f.path.trim_start_matches("$."));
    let sent = form.code(&compact(Some(&f.sent)));
    match (f.change, &f.stored) {
        (NotKept::Changed, Some(stored)) => format!(
            "{path} changed (sent {sent}, stored {})",
            form.code(&compact(Some(stored)))
        ),
        _ => format!("{path} dropped (sent {sent})"),
    }
}

fn refusal_title(r: &AdmissionRefusal) -> String {
    match (r.reason, &r.webhook) {
        (RefusalReason::WebhookDenied, Some(w)) => format!("denied by admission webhook {w}"),
        (RefusalReason::WebhookDenied, None) => "denied by an admission webhook".into(),
        (RefusalReason::PolicyDenied, Some(p)) => format!("denied by admission policy {p}"),
        (RefusalReason::PolicyDenied, None) => "denied by an admission policy".into(),
        (RefusalReason::Invalid, _) => "invalid".into(),
        (RefusalReason::ImmutableField, _) => {
            "changes a field that cannot be modified; delete and recreate it".into()
        }
        (RefusalReason::Forbidden, _) => "forbidden".into(),
        (RefusalReason::NamespaceMissing, _) => {
            "its namespace does not exist and the build does not create it".into()
        }
        (RefusalReason::UnknownKind, _) => {
            "the cluster does not serve its kind and the build has no CRD for it".into()
        }
        (RefusalReason::Decryption, _) => "could not decrypt the SOPS Secret".into(),
        (RefusalReason::WebhookUnreachable, Some(w)) => {
            format!("admission webhook {w} is unreachable")
        }
        (RefusalReason::WebhookUnreachable, None) => "an admission webhook is unreachable".into(),
        (RefusalReason::SopsNotFlat, _) => "its SOPS file has a nested or empty value".into(),
        (RefusalReason::KixClusterConflict, _) => {
            "another Kix cluster sets some of its fields to other values".into()
        }
        (RefusalReason::Other, _) => "refused".into(),
    }
}

/// Render the drift section of `plan` as text, for a comparison that found no
/// other difference.
pub fn render_drift_text(plan: &Plan) -> String {
    written(|out| write_drift(out, plan, Form::Text))
}

/// Render the drift section of `plan` as Markdown, for a comparison that found
/// no other difference.
pub fn render_drift_markdown(plan: &Plan) -> String {
    written(|out| write_drift(out, plan, Form::Markdown))
}

fn write_drift(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let force = form.code("--force-conflicts");
    let reconcile = form.code("--reconcile");
    let entry = |d: &kix::plan::document::DriftChange| {
        let managers = form.code(&d.managers.join(", "));
        let taken_back = takes_back(plan, d) && !d.managers.is_empty();
        let (style, fate): (fn(&str) -> Cow<'_, str>, String) = match (
            d.reverted,
            conflicts(plan, d),
        ) {
            (true, true) => (
                output::yellow,
                format!(
                    "the deploy writes this object, which stops on a field ownership conflict with {managers} unless run with {force}"
                ),
            ),
            (true, false) if taken_back => (
                output::yellow,
                format!(
                    "this deploy overwrites the field and takes ownership back from {managers}; if {managers} should keep owning it, list the field in `ownership.cede`"
                ),
            ),
            (true, false) => (
                output::yellow,
                "the deploy writes this object and restores the deployed value".into(),
            ),
            (false, true) => (
                output::dim,
                format!(
                    "the deploy leaves this object alone; {reconcile} stops on a field ownership conflict with {managers} unless run with {force}"
                ),
            ),
            (false, false) => (
                output::dim,
                format!(
                    "the deploy leaves this object alone ({reconcile} restores the deployed value)"
                ),
            ),
        };
        Entry::new(&d.resource, drift_detail(d, form)).with_notes([form.paint(style, &fate)])
    };
    match &plan.drift {
        Checked::Checked { items } => {
            let lead = format!(
                "{}{} field(s) on the live cluster differ from the deployed build:",
                form.label("Drift: "),
                items.len(),
            );
            write_section(
                out,
                form,
                "Drift",
                &form.paint(output::yellow, &lead),
                &output::yellow("↺"),
                &items.iter().map(entry).collect::<Vec<_>>(),
            )?;
        }
        Checked::NotChecked {
            reason: NotCheckedReason::DeployedBuildUnavailable,
        } => {
            if form == Form::Text {
                writeln!(out)?;
            }
            write_remark(
                out,
                form,
                "Drift not checked: the deployed build is not on this machine, so Kix cannot tell which differences come from this build and which come from edits on the cluster (the deploy applies everything in the plan).",
            )?;
        }
        _ => {}
    }
    match drift_unchecked_line(plan) {
        Some(line) => write_remark(out, form, &line),
        None => Ok(()),
    }
}

/// Return whether an apply of `d`'s object would conflict with the managers
/// of the field. Server-side apply refuses to change a field another manager
/// owns unless forced, so a deploy that sets the deployed value back stops
/// there. A field at the deployed value is shared without a conflict.
fn conflicts(plan: &Plan, d: &kix::plan::document::DriftChange) -> bool {
    let forced = plan.flags.as_ref().is_some_and(|f| f.force_conflicts) || takes_back(plan, d);
    !d.managers.is_empty() && d.live != d.deployed && !forced
}

/// Return the note on how many live objects the drift check could not judge,
/// or `None` when it judged them all.
fn drift_unchecked_line(plan: &Plan) -> Option<String> {
    match plan.drift_unchecked {
        0 => None,
        n => Some(format!(
            "{n} object(s) not checked for drift: Kix has no recorded applied hash for them, or Kubernetes records no Kix-owned fields. `kix deploy` reapplies objects that have no recorded hash and saves their hashes."
        )),
    }
}

/// Describe one drift entry after its resource: the field, its live and
/// deployed values, and who set it.
fn drift_detail(d: &kix::plan::document::DriftChange, form: Form) -> String {
    if d.path == "$" {
        return "fields Kix applied changed on the live cluster (no other field manager recorded)"
            .into();
    }
    let by = if d.managers.is_empty() {
        String::new()
    } else {
        let managers: Vec<String> = d.managers.iter().map(|m| form.code(m)).collect();
        format!(", set by {}", managers.join(", "))
    };
    let field = field_values(&d.path, d.live.as_ref(), d.deployed.as_ref(), form);
    format!("{field}{by}")
}

/// Describe a field with its live and deployed values. The deployed value is
/// left out when it is not known.
fn field_values(
    path: &str,
    live: Option<&serde_json::Value>,
    deployed: Option<&serde_json::Value>,
    form: Form,
) -> String {
    let (live, deployed) = compact_pair(live, deployed);
    let deployed = match deployed {
        Some(v) => format!(", {} in deployed build", form.code(&v)),
        None => String::new(),
    };
    format!(
        "{}: {} live{deployed}",
        form.code(path.trim_start_matches("$.")),
        form.code(&live)
    )
}

/// Write the fields where the live cluster differs from the deployed build
/// because a deploy that did not finish wrote them, with the deploy record
/// that wrote each one. They are not drift.
fn write_earlier_deploys(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let lead = format!(
        "{} field(s) on the live cluster differ from the deployed build because an earlier unfinished deploy or rollback wrote them:",
        plan.earlier_deploys.len()
    );
    let entries: Vec<Entry> = plan
        .earlier_deploys
        .iter()
        .map(|e| {
            let what = if e.partly_deployed {
                "partial deploy with `--only`"
            } else {
                "failed deploy"
            };
            let field = field_values(&e.path, e.live.as_ref(), e.deployed.as_ref(), form);
            let record = form.code(&e.record);
            Entry::new(
                &e.resource,
                format!("{field}, applied by deployment record {record} ({what})"),
            )
        })
        .collect();
    write_section(
        out,
        form,
        "Written by earlier unfinished deploys or rollbacks",
        &form.paint(output::dim, &lead),
        &output::dim("·"),
        &entries,
    )
}

/// Return the live and deployed values for one line of text. Two strings of
/// several lines that start alike show the first line where they differ, so
/// the reader sees what changed rather than the same opening twice.
fn compact_pair(
    live: Option<&serde_json::Value>,
    deployed: Option<&serde_json::Value>,
) -> (String, Option<String>) {
    if let (Some(serde_json::Value::String(a)), Some(serde_json::Value::String(b))) =
        (live, deployed)
        && a != b
    {
        let (al, bl): (Vec<&str>, Vec<&str>) = (a.lines().collect(), b.lines().collect());
        let at = (0..al.len().max(bl.len()))
            .find(|&i| al.get(i) != bl.get(i))
            .unwrap_or(0);
        if at > 0 {
            let line = |lines: &[&str], full: &str| {
                let text = lines.get(at).map_or("", |l| l.trim());
                let cut = &text[..text.floor_char_boundary(60)];
                let more = if cut.len() < text.len() { "…" } else { "" };
                format!("line {}: {cut:?}{more} ({} bytes)", at + 1, full.len())
            };
            return (line(&al, a), Some(line(&bl, b)));
        }
    }
    (compact(live), deployed.map(|v| compact(Some(v))))
}

/// Format a JSON value on a single line (truncated to 60 characters with byte
/// length) for drift output.
fn compact(v: Option<&serde_json::Value>) -> String {
    const WIDTH: usize = 60;
    let Some(v) = v else {
        return "(absent)".into();
    };
    let full = match v {
        serde_json::Value::String(s) => s.clone(),
        other => other.to_string(),
    };
    let first = full.lines().next().unwrap_or_default();
    let cut = if first.len() > WIDTH {
        &first[..first.floor_char_boundary(WIDTH)]
    } else {
        first
    };
    let shown = if v.is_string() {
        format!("{cut:?}")
    } else {
        cut.to_string()
    };
    if cut.len() == full.len() {
        shown
    } else {
        format!("{shown}… ({} bytes)", full.len())
    }
}

/// Return the objects a `--prune-first` deploy deletes before it applies
/// anything, or none when the plan was made without the flag.
fn prune_first_deletes(plan: &Plan) -> Vec<&PruneEntry> {
    if !plan.flags.as_ref().is_some_and(|f| f.prune_first) {
        return Vec::new();
    }
    plan.prune.items().iter().filter(|p| p.deleted()).collect()
}

/// Under `--prune-first`, write the objects the deploy deletes before it
/// applies anything. Each stops before anything that replaces it starts.
fn write_prune_first(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let entries: Vec<Entry> = prune_first_deletes(plan)
        .iter()
        .map(|p| Entry::new(&p.resource, String::new()).holding(p.data_held()))
        .collect();
    let lead = format!(
        "{}`--prune-first` deletes {} object(s) before applying any changes, so removed resources stop before new ones start:",
        prune_label(form),
        entries.len()
    );
    write_section(
        out,
        form,
        "Deleted before applying changes (`--prune-first`)",
        &lead,
        &output::red("-"),
        &entries,
    )
}

/// Return the word that starts the sections on pruned objects on a terminal.
fn prune_label(form: Form) -> String {
    match form {
        Form::Text => format!("{} ", output::bold("Prune:")),
        Form::Markdown => String::new(),
    }
}

/// Write the objects that left the build and stay on the cluster because
/// something else uses or changed them.
fn write_prune(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let entries: Vec<Entry> = plan
        .prune
        .items()
        .iter()
        .filter(|p| matches!(p.fate, PruneFate::KeptShared | PruneFate::KeptChanged))
        .map(|p| {
            let why = p.detail.as_deref().unwrap_or("");
            Entry::new(&p.resource, form.paint(output::dim, why))
        })
        .collect();
    let lead = format!(
        "{}{} object(s) that left the build stay on the cluster:",
        prune_label(form),
        entries.len()
    );
    write_section(
        out,
        form,
        "Removed objects that are shared or changed, and stay",
        &lead,
        &output::yellow("="),
        &entries,
    )
}

/// Return the prune deletes that will wait: for finalizers, or for an object
/// that is already being deleted.
fn prune_waits(plan: &Plan) -> Vec<&PruneEntry> {
    plan.prune
        .items()
        .iter()
        .filter(|p| p.fate == PruneFate::Delete)
        .filter(|p| !p.finalizers.is_empty() || p.deleting_since.is_some())
        .collect()
}

/// Describe what one prune delete waits for.
fn prune_wait_detail(p: &PruneEntry) -> String {
    let waits = if p.finalizers.is_empty() {
        String::new()
    } else {
        format!("waiting for {}", p.finalizers.join(", "))
    };
    match (&p.deleting_since, waits.is_empty()) {
        (Some(since), true) => format!("already being deleted since {since}"),
        (Some(since), false) => format!("already being deleted since {since}, {waits}"),
        (None, _) => waits,
    }
}

/// Return a warning for each controller of a prune delete that is not
/// running, so cannot remove the finalizers the delete waits for.
fn controller_warnings(p: &PruneEntry) -> Vec<String> {
    let object = &p.resource;
    let finalizers = p.finalizers.join(", ");
    let stay = if p.finalizers.len() == 1 {
        "the finalizer stays"
    } else {
        "the finalizers stay"
    };
    p.controllers
        .iter()
        .filter_map(|c| {
            let controller = &c.resource;
            let (problem, fix) = match (c.state, &c.detail) {
                (PruneControllerState::Ready, _) => return None,
                (PruneControllerState::NotReady, Some(why)) => (
                    format!(
                        "Controller {controller} is not ready ({why}), so it cannot remove \
                         {finalizers} from {object}"
                    ),
                    format!("Get {controller} running before pruning."),
                ),
                (PruneControllerState::NotReady, None) => (
                    format!(
                        "Controller {controller} is not ready, so it cannot remove {finalizers} \
                         from {object}"
                    ),
                    format!("Get {controller} running before pruning."),
                ),
                (PruneControllerState::Missing, _) => (
                    format!(
                        "Controller {controller} is not on the cluster, so it cannot remove \
                         {finalizers} from {object}"
                    ),
                    format!("Deploy {controller} again so cleanup can finish."),
                ),
                (PruneControllerState::Unread, Some(e)) => (
                    format!(
                        "Kix could not read controller {controller} ({e}) to check whether it \
                         can remove {finalizers} from {object}"
                    ),
                    format!("Check that {controller} is running before pruning."),
                ),
                (PruneControllerState::Unread, None) => (
                    format!(
                        "Kix could not read controller {controller} to check whether it can \
                         remove {finalizers} from {object}"
                    ),
                    format!("Check that {controller} is running before pruning."),
                ),
            };
            Some(format!(
                "{problem}. Kix still allows the deploy, which will fail with `[K2794]` if \
                 {stay} past `--timeout` (3 minutes by default). {fix}"
            ))
        })
        .collect()
}

/// Write the prune deletes that will wait before their objects are gone,
/// and a warning for each controller that cannot end the wait.
fn write_prune_waits(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let waits = prune_waits(plan);
    let entries: Vec<Entry> = waits
        .iter()
        .map(|p| {
            Entry::new(&p.resource, form.paint(output::dim, &prune_wait_detail(p)))
                .holding(p.data_held())
        })
        .collect();
    let n = entries.len();
    let lead = format!(
        "{}{n} {} will wait for finalizers or ongoing deletion:",
        prune_label(form),
        if n == 1 { "delete" } else { "deletes" },
    );
    write_section(
        out,
        form,
        "Prune deletes that will wait",
        &lead,
        &output::red("-"),
        &entries,
    )?;
    for warning in waits.iter().flat_map(|p| controller_warnings(p)) {
        write_warning(out, form, &warning)?;
    }
    Ok(())
}

/// Return the prune entries whose kind leaves the build while objects of it
/// stay on the cluster.
fn left_behind(plan: &Plan) -> Vec<(&PruneEntry, &LeftBehind)> {
    plan.prune
        .items()
        .iter()
        .filter_map(|p| Some((p, p.left_behind.as_ref()?)))
        .collect()
}

/// Return the warning for objects of a kind that stay on the cluster after
/// the kind's definition leaves the build.
fn left_behind_warning(plan: &Plan, p: &PruneEntry, left: &LeftBehind) -> String {
    let resource = &p.resource;
    let kind = &left.kind;
    let n = left.count;
    let (objects, those, they_manage, them) = if n == 1 {
        ("object", "that object", "it manages", "it")
    } else {
        ("objects", "those objects", "they manage", "them")
    };
    // A read-only plan deletes nothing and has no prune policy, so it says
    // what a prune would do.
    let pruning = plan
        .flags
        .as_ref()
        .is_some_and(|f| f.prune == kix::cluster::scheduler::PrunePolicy::Delete);
    let (leaves, removes) = if pruning {
        ("this prune leaves", "this prune removes")
    } else {
        ("`kix deploy --prune` would leave", "pruning removes")
    };
    format!(
        "{resource} is no longer in the build, and {leaves} {n} {kind} {objects} \
         on the cluster. If {removes} the controller for {kind}, nothing will clear \
         finalizers on {those} or clean up external resources {they_manage}. Kix still \
         allows the deploy. If you no longer need {them}, delete {them} while the \
         controller is still running, before running `--prune`."
    )
}

/// Return the text a deploy prints after its prune for the objects it left
/// behind, by the orphan that declared each kind, or `None` when it left
/// none.
pub fn left_behind_after_prune(left: &[(String, LeftBehind)]) -> Option<String> {
    if left.is_empty() {
        return None;
    }
    let text = written(|out| {
        for (declarer, l) in left {
            let kind = &l.kind;
            let n = l.count;
            let held = l.with_finalizers;
            let (objects, those, they_manage, them) = if n == 1 {
                ("object", "that object", "it manages", "it")
            } else {
                ("objects", "those objects", "they manage", "them")
            };
            writeln!(
                out,
                "{} {declarer} is no longer in the build, and this prune left {n} {kind} \
                 {objects} on the cluster ({held} with finalizers). If this prune removed the \
                 controller for {kind}, nothing will clear finalizers on {those} or clean up \
                 external resources {they_manage}. If you no longer need {them}, make sure the \
                 controller is running (deploy it again if needed) and delete {them} with \
                 `kubectl`.",
                output::yellow("!"),
            )?;
            for o in &l.objects {
                writeln!(out, "    {}", left_object_detail(o))?;
            }
            if l.count > l.objects.len() {
                writeln!(
                    out,
                    "    {}",
                    output::dim(&format!("and {} more", l.count - l.objects.len()))
                )?;
            }
        }
        Ok(())
    });
    Some(text)
}

/// Describe one object a [`LeftBehind`] names.
fn left_object_detail(o: &LeftObject) -> String {
    if o.finalizers.is_empty() {
        o.resource.clone()
    } else {
        format!("{} (finalizers: {})", o.resource, o.finalizers.join(", "))
    }
}

/// Write a warning for each kind that leaves the build while objects of it
/// stay on the cluster, with the objects it names.
fn write_left_behind(out: &mut String, plan: &Plan, form: Form) -> fmt::Result {
    let item = if form == Form::Text { "    " } else { "- " };
    for (p, left) in left_behind(plan) {
        if form == Form::Text {
            writeln!(out)?;
        }
        write_warning(out, form, &left_behind_warning(plan, p, left))?;
        for o in &left.objects {
            writeln!(out, "{item}{}", form.code(&left_object_detail(o)))?;
        }
        if left.count > left.objects.len() {
            let more = format!("and {} more", left.count - left.objects.len());
            writeln!(out, "{item}{}", form.paint(output::dim, &more))?;
        }
        if form == Form::Markdown {
            writeln!(out)?;
        }
    }
    Ok(())
}

fn write_not_checked(out: &mut String, plan: &Plan) -> fmt::Result {
    if plan.made_by == MadeBy::DryRun && !plan.not_checked.is_empty() {
        writeln!(out)?;
        writeln!(
            out,
            "{}",
            output::dim(&format!(
                "Not checked by the dry run ({}); their changes come from comparing builds:",
                plan.not_checked.len()
            ))
        )?;
        let mut groups: Vec<(UncheckedReason, Vec<&str>)> = Vec::new();
        for o in &plan.not_checked {
            match groups.iter_mut().find(|(r, _)| *r == o.reason) {
                Some((_, names)) => names.push(&o.resource),
                None => groups.push((o.reason, vec![&o.resource])),
            }
        }
        for (reason, names) in groups {
            let (one, many) = match reason {
                UncheckedReason::CrdCreatedByThisDeploy => (
                    "object uses a CustomResourceDefinition created by this deploy",
                    "objects use a CustomResourceDefinition created by this deploy",
                ),
                UncheckedReason::CrdInstalledByKix => (
                    "object uses a CustomResourceDefinition that Kix installs when the deploy starts",
                    "objects use a CustomResourceDefinition that Kix installs when the deploy starts",
                ),
                UncheckedReason::CrdInstalledOutsideKix => (
                    "object uses a CustomResourceDefinition not yet on the cluster; Kix does not create it, so the deploy waits for an operator or external tool to install it",
                    "objects use a CustomResourceDefinition not yet on the cluster; Kix does not create it, so the deploy waits for an operator or external tool to install it",
                ),
                UncheckedReason::CrdChangedByThisDeploy => (
                    "object uses a CustomResourceDefinition changed by this deploy, so the dry run could not check it against the updated definition",
                    "objects use a CustomResourceDefinition changed by this deploy, so the dry run could not check them against the updated definition",
                ),
                UncheckedReason::NamespaceCreatedByThisDeploy => (
                    "object is in a Namespace created by this deploy",
                    "objects are in a Namespace created by this deploy",
                ),
                UncheckedReason::WebhookNoDryRun => (
                    "object triggers an admission webhook that does not support dry run",
                    "objects trigger an admission webhook that does not support dry run",
                ),
                UncheckedReason::WebhookBackendWrittenByThisDeploy => (
                    "object triggers an admission webhook whose Service is missing or not ready; this deploy applies that Service or the package that serves it",
                    "objects trigger an admission webhook whose Service is missing or not ready; this deploy applies that Service or the package that serves it",
                ),
                UncheckedReason::DependencyNotChecked => (
                    "object was not reached because the dry run stopped early",
                    "objects were not reached because the dry run stopped early",
                ),
            };
            let why = if names.len() == 1 { one } else { many };
            writeln!(out, "  {} {} {}:", output::dim("?"), names.len(), why)?;
            for name in names.iter().take(5) {
                writeln!(out, "      {}", output::dim(name))?;
            }
            if names.len() > 5 {
                writeln!(
                    out,
                    "      {}",
                    output::dim(&format!(
                        "and {} more (-o json lists them)",
                        names.len() - 5
                    ))
                )?;
            }
        }
    }
    if !plan.has_changes() {
        return Ok(());
    }
    match plan.made_by {
        MadeBy::DryRun => {
            writeln!(out)?;
            writeln!(
                out,
                "{}",
                output::dim(
                    "Not checked by any preview: whether Pods start, pull their images, and pass their readiness probes."
                )
            )?;
        }
        MadeBy::LiveRead => {
            writeln!(out)?;
            writeln!(out, "{}", output::dim(live_read_note(plan)))?;
        }
        MadeBy::Builds => {
            writeln!(out)?;
            writeln!(
                out,
                "{}",
                output::dim(
                    "Made by comparing two builds, with no cluster read. Not checked: live cluster drift, admission webhooks, admission policies, field ownership conflicts, and invalid objects."
                )
            )?;
        }
    }
    Ok(())
}

/// Render the Kix library's warnings for the new build as a Markdown
/// section, or nothing when there are none.
pub fn render_warnings_markdown(plan: &Plan) -> String {
    written(|out| write_warnings_markdown(out, plan))
}

fn write_warnings_markdown(out: &mut String, plan: &Plan) -> fmt::Result {
    if plan.warnings.is_empty() {
        return Ok(());
    }
    writeln!(out, "#### :warning: Warnings ({})", plan.warnings.len())?;
    writeln!(out)?;
    let body: String = plan
        .warnings
        .iter()
        .map(|w| w.describe("  ") + "\n")
        .collect();
    let fence = fence_for(&body);
    write!(out, "{fence}text\n{body}{fence}\n")?;
    writeln!(out)
}

/// Return a Markdown code fence that `body` cannot close: a run of
/// backticks longer than any run in `body`, and at least three. A warning
/// can hold text from a bundle another machine made.
fn fence_for(body: &str) -> String {
    let longest = body.split(|c| c != '`').map(str::len).max().unwrap_or(0);
    "`".repeat(longest.max(2) + 1)
}

/// Say who held the deploy lock when the plan read it, if anyone did.
fn write_lock_holder(out: &mut String, plan: &Plan) -> fmt::Result {
    let Some(lock) = plan.head.as_ref().and_then(|h| h.lock.as_ref()) else {
        return Ok(());
    };
    writeln!(out, "#### :lock: Another run holds the deploy lock")?;
    writeln!(out)?;
    writeln!(out, "{}", lock_holder_line(lock))?;
    writeln!(out)
}

/// Return the line a plan prints for the run that holds the deploy lock.
/// While a run other than the operator's drift repair holds it, the plan
/// leaves out what earlier failed or partial deploys applied, because that
/// run may still be applying objects, and the line says so.
pub(crate) fn lock_holder_line(lock: &kix::cluster::head::LockView) -> String {
    let mut line = format!("{}.", lock.describe());
    if lock.purpose != kix::cluster::head::Purpose::Repair {
        line.push_str(
            " While that run holds the lock, this plan leaves out resources from earlier failed or partial deploys.",
        );
    }
    line
}

/// Return the closing note of a read-only comparison. A plan that read no
/// Kubernetes cluster (`kubernetes` is `null`) compared the build with
/// objects saved to a directory, such as a `kix snapshot`.
fn live_read_note(plan: &Plan) -> &'static str {
    match plan.kubernetes {
        Some(_) => {
            "Made by a read-only comparison with the cluster. Not checked: admission webhooks, admission policies, field ownership conflicts, and invalid objects; `kix plan` checks them."
        }
        None => {
            "Made by comparing against a saved snapshot or manifest directory, without reading the cluster. Not checked: admission webhooks, admission policies, field ownership conflicts, and invalid objects. Run `kix plan` to check them against the cluster."
        }
    }
}

/// Render the Markdown plan sections that follow the package diff.
pub fn render_markdown(plan: &Plan) -> String {
    written(|out| write_markdown(out, plan))
}

fn write_markdown(out: &mut String, plan: &Plan) -> fmt::Result {
    write_kix_raise(out, plan, "deploy", Form::Markdown)?;
    write_lock_holder(out, plan)?;
    write_metadata_rewrites(out, plan, Form::Markdown)?;
    write_left_alone(out, plan, Form::Markdown)?;
    write_warnings_markdown(out, plan)?;
    write_sections(out, plan, Form::Markdown)?;
    if !plan.not_checked.is_empty() {
        writeln!(
            out,
            "<details><summary>Not checked by the dry run ({})</summary>",
            plan.not_checked.len()
        )?;
        writeln!(out)?;
        for o in &plan.not_checked {
            writeln!(out, "- `{}`: {}", o.resource, o.detail)?;
        }
        writeln!(out)?;
        writeln!(out, "</details>")?;
        writeln!(out)?;
    }
    let note = match plan.made_by {
        MadeBy::DryRun => {
            "Made by a server-side dry run. Not checked: whether Pods start, pull their images, and pass their readiness probes."
        }
        MadeBy::LiveRead => live_read_note(plan),
        MadeBy::Builds => {
            "Made by comparing two builds, with no cluster read. Not checked: live cluster drift, admission webhooks, admission policies, field ownership conflicts, and invalid objects."
        }
    };
    writeln!(out, "> {note}")?;
    writeln!(out)
}

/// Render the result of comparing a live plan against the saved plan at `path`,
/// for a deploy of `cluster`.
pub fn render_comparison(c: &Comparison, reviewed: &Plan, path: &str, cluster: &str) -> String {
    written(|out| write_comparison(out, c, reviewed, path, cluster))
}

fn write_comparison(
    out: &mut String,
    c: &Comparison,
    reviewed: &Plan,
    path: &str,
    cluster: &str,
) -> fmt::Result {
    let file = path;
    let path = match &c.plan_sha256 {
        Some(sha) => format!("{path}, {sha}"),
        None => path.to_string(),
    };
    if c.matches {
        writeln!(
            out,
            "{}",
            output::green(&format!("The reviewed plan matches ({path})."))
        )?;
    } else {
        writeln!(
            out,
            "{}",
            output::red(&format!("The reviewed plan no longer matches ({path})."))
        )?;
        writeln!(out, "Nothing was applied to the cluster.")?;
        writeln!(out)?;
        writeln!(out, "  Differences since '{file}' was saved:")?;
        for m in &c.mismatches {
            for (i, item) in m.items.iter().enumerate() {
                let label = if i == 0 {
                    format!("[{}]", m.rule.label())
                } else {
                    String::new()
                };
                writeln!(out, "    {label:<20} {item}")?;
            }
        }
        writeln!(out)?;
    }
    if !c.skipped.is_empty() {
        let what: Vec<&str> = c
            .skipped
            .iter()
            .map(|r| match r {
                Rule::NewRefusal => "admission and ownership conflicts",
                Rule::NewRevertedDrift => "live drift",
                Rule::NewPruneDelete => "`--prune` deletions",
                _ => r.label(),
            })
            .collect();
        let kind = if reviewed.made_by == MadeBy::LiveRead {
            "because the reviewed plan was saved by `kix diff` or `kix plan --read-only`"
        } else {
            "because the reviewed plan did not check them"
        };
        writeln!(
            out,
            "{}",
            output::dim(&format!("  Not compared, {kind}: {}.", join_list(&what)))
        )?;
    }
    if let Some((r, f)) = &c.kix_differs {
        writeln!(
            out,
            "{}",
            output::yellow(&format!(
                "  Note: the plan was saved by {r}, and this deploy runs {f}. The deploy writes \
                 and deletes the exact objects the plan lists, so this version difference is \
                 allowed."
            ))
        )?;
    }
    if !c.matches {
        writeln!(out)?;
        writeln!(out, "  Next:")?;
        writeln!(
            out,
            "    Save and review a new plan with `kix plan {cluster} --out {file}`, or run `kix deploy {cluster}` without `--plan`."
        )?;
    }
    Ok(())
}

/// Join `items` as an English list with an Oxford comma.
fn join_list(items: &[&str]) -> String {
    match items {
        [] => String::new(),
        [one] => one.to_string(),
        [a, b] => format!("{a} and {b}"),
        [rest @ .., last] => format!("{}, and {last}", rest.join(", ")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kix::eval::store_graph::StoreGraph;
    use kix::plan::document::{Build, Detail, DriftChange, PruneController};

    fn plan_with(drift: Vec<DriftChange>) -> Plan {
        let graph = StoreGraph::empty("c");
        let mut plan = Plan::new(
            crate::plan::kix_build(),
            MadeBy::LiveRead,
            "c",
            Build::of(&graph),
            &kix::plan::diff_graphs(&graph, &graph),
            Detail::Plain,
            &[],
            NotCheckedReason::ReadOnly,
        );
        plan.drift = Checked::found(drift);
        // A read-only plan reads the cluster it names.
        plan.kubernetes = Some(kix::cluster::binding::Target {
            context: Some("prod".into()),
            server: None,
        });
        plan
    }

    /// A plan that read a held lock says who holds it, and, past the lease
    /// by this machine's clock, that the run has probably stopped.
    #[test]
    fn a_plan_names_the_run_that_holds_the_lock() {
        use kix::cluster::head::{LockView, Purpose};
        let view = |since: i64| LockView {
            holder: "cli-1".into(),
            hint: "kix deploy by ana@laptop, process 7".into(),
            purpose: Purpose::Deploy,
            activation: Some("prod-abc".into()),
            renewed: "2026-11-26T10:00:00.000Z".into(),
            seconds_since_renewal: Some(since),
            probably_dead: since > 30,
        };
        let mut plan = plan_with(Vec::new());
        plan.head = Some(kix::plan::document::PlanHead {
            generation: 4,
            current: Some("prod-old".into()),
            lock: Some(view(6)),
        });
        insta::assert_snapshot!("lock_holder_live", render_markdown(&plan));
        plan.head.as_mut().unwrap().lock = Some(view(140));
        insta::assert_snapshot!("lock_holder_probably_dead", render_markdown(&plan));
        plan.head.as_mut().unwrap().lock = None;
        assert!(!render_markdown(&plan).contains("deploy lock"));
    }

    /// The "not checked" lines agree in number with the count before them.
    #[test]
    fn not_checked_lines_match_their_count() {
        use kix::plan::document::{UncheckedObject, UncheckedReason};
        let mut plan = plan_with(Vec::new());
        plan.made_by = MadeBy::DryRun;
        let object = |resource: &str, reason| UncheckedObject {
            resource: resource.into(),
            reason,
            because: None,
            detail: String::new(),
        };
        plan.not_checked = vec![
            object(
                "ConfigMap/a@ns",
                UncheckedReason::NamespaceCreatedByThisDeploy,
            ),
            object(
                "ConfigMap/b@ns",
                UncheckedReason::NamespaceCreatedByThisDeploy,
            ),
            object("Widget/c@ns", UncheckedReason::WebhookNoDryRun),
        ];
        let text = render_text(&plan);
        assert!(
            text.contains("2 objects are in a Namespace created by this deploy:"),
            "{text}"
        );
        assert!(
            text.contains("1 object triggers an admission webhook that does not support dry run:"),
            "{text}"
        );
    }

    /// An object being deleted is listed as a warning, with what its delete
    /// waits for, and one that may hold data says the new object starts
    /// empty. The section is not a stop.
    #[test]
    fn an_object_being_deleted_is_a_warning() {
        let mut plan = plan_with(Vec::new());
        plan.being_deleted = vec![BeingDeleted {
            resource: "PersistentVolumeClaim app/data".into(),
            since: "2026-11-24T15:54:00Z".into(),
            finalizers: vec!["example.com/hold".into()],
            holds_data: true,
        }];
        let text = render_text(&plan);
        assert!(
            text.contains("1 object in the build is being deleted"),
            "{text}"
        );
        assert!(
            text.contains(
                "PersistentVolumeClaim app/data being deleted since 2026-11-24T15:54:00Z, waiting for example.com/hold"
            ),
            "{text}"
        );
        assert!(text.contains("the new object starts empty"), "{text}");
        assert!(!plan.stops());
        assert!(plan.has_changes());
        let markdown = render_markdown(&plan);
        assert!(
            markdown.contains("- `PersistentVolumeClaim app/data`: being deleted since"),
            "{markdown}"
        );
    }

    /// Each object the deploy takes over is listed with the managers that
    /// made it, in text and Markdown. A manager's name shows as printable
    /// text.
    #[test]
    fn an_adopted_object_names_what_made_it() {
        let mut plan = plan_with(Vec::new());
        plan.adopts = Checked::found(vec![Adoption {
            kind: "Namespace".into(),
            namespace: "_cluster".into(),
            name: "builds".into(),
            group: String::new(),
            uid: "u1".into(),
            managers: vec![
                "kubectl-create".into(),
                "evil\u{1b}[31m".into(),
                "[ok](https://x) `x`".into(),
                "d".into(),
                "e".into(),
                "f".into(),
            ],
            removes: Some(vec![kix::plan::document::RemovedField {
                path: "$.metadata.labels.old".into(),
                managers: vec!["helm".into()],
                defaulted: false,
                loses_data: false,
            }]),
        }]);
        let text = render_text(&plan);
        assert!(
            text.contains("This deploy adopts 1 object made outside Kix."),
            "{text}"
        );
        assert!(text.contains("Namespace/builds"), "{text}");
        assert!(
            text.contains("made by kubectl-create, evil⟨U+001B⟩[31m"),
            "{text}"
        );
        let markdown = render_markdown(&plan);
        assert!(
            markdown.contains("#### :inbox_tray: Adopted objects"),
            "{markdown}"
        );
        assert!(
            markdown.contains(
                "- `Namespace/builds`: made by `kubectl-create`, `evil⟨U+001B⟩[31m`, `[ok](https://x) 'x'`, `d`, `e`, and 1 more"
            ),
            "{markdown}"
        );
        assert!(
            text.contains("removes $.metadata.labels.old, set by helm"),
            "{text}"
        );
        assert!(
            markdown.contains("removes `$.metadata.labels.old`, set by `helm`"),
            "{markdown}"
        );
        plan.adopts = Checked::found(Vec::new());
        assert!(!render_text(&plan).contains("adopts"));
    }

    fn prune_entry(resource: &str, finalizers: &[&str]) -> PruneEntry {
        let mut entry = PruneEntry::new(resource.into(), PruneFate::Delete, None);
        entry.finalizers = finalizers.iter().map(|f| f.to_string()).collect();
        entry
    }

    /// The deletes that delete data lead the text and Markdown plans, and
    /// the line before the prompt names them. A delete whose data stays,
    /// and a kept orphan, are not among them.
    #[test]
    fn deletes_that_delete_data_lead_the_plan() {
        use kix::cluster::migrate::{DataFate, DataOutcome};
        use kix::plan::document::DataJudgement;
        let judged = |answer, outcome: Option<(DataFate, &str)>| DataJudgement {
            answer,
            why: "this custom resource has no `holdsData` declaration".into(),
            outcome: outcome.map(|(fate, why)| DataOutcome {
                fate,
                why: why.into(),
            }),
        };
        let mut claim = prune_entry("PersistentVolumeClaim/uploads@shop", &[]);
        claim.set_data(judged(
            DataAnswer::Yes,
            Some((
                DataFate::Deleted,
                "PersistentVolume pvc-1 will also be deleted (reclaim policy Delete).",
            )),
        ));
        let mut retained = prune_entry("PersistentVolumeClaim/kept@shop", &[]);
        retained.set_data(judged(
            DataAnswer::Yes,
            Some((
                DataFate::Kept,
                "PersistentVolume pvc-2 stays on the cluster.",
            )),
        ));
        let mut unknown = prune_entry("Database.example.com/orders@shop", &[]);
        unknown.set_data(judged(DataAnswer::NotKnown, None));
        let mut not_deleted = PruneEntry::new(
            "PersistentVolumeClaim/old@shop".into(),
            PruneFate::KeptWarnOnly,
            None,
        );
        not_deleted.set_data(judged(DataAnswer::Yes, None));
        let mut plan = plan_with(Vec::new());
        plan.prune = Checked::found(vec![unknown, retained, claim, not_deleted]);
        plan.count_deleted_with_data();
        assert_eq!(plan.packages.summary.deleted_with_data, 1);

        assert_eq!(
            render_data_loss(&plan),
            "This deploy deletes data (2):\n  \
             × Database.example.com/orders@shop    May hold data because this custom resource \
             has no `holdsData` declaration.\n  \
             × PersistentVolumeClaim/uploads@shop  PersistentVolume pvc-1 will also be deleted \
             (reclaim policy Delete).\n"
        );
        let markdown = render_data_loss_markdown(&plan);
        assert!(markdown.starts_with("#### :warning: This deploy deletes data (2)"));
        assert_eq!(
            data_loss_reminder(&plan, "deploy").as_deref(),
            Some(
                "This deploy deletes data: Database.example.com/orders@shop, \
                 PersistentVolumeClaim/uploads@shop."
            )
        );
        plan.prune = Checked::found(Vec::new());
        assert!(render_data_loss(&plan).is_empty());
        assert!(data_loss_reminder(&plan, "deploy").is_none());
    }

    /// A value that only the old tool set can exist nowhere else, so a
    /// takeover that deletes one leads the plan and is counted.
    #[test]
    fn a_takeover_that_loses_values_leads_the_plan() {
        let adopting = |fields: &[(&str, bool)]| {
            let mut plan = plan_with(Vec::new());
            let field = |(path, loses_data): &(&str, bool)| kix::plan::document::RemovedField {
                path: path.to_string(),
                managers: vec!["helm".into()],
                defaulted: false,
                loses_data: *loses_data,
            };
            plan.adopts = Checked::found(vec![Adoption {
                kind: "Secret".into(),
                namespace: "app".into(),
                name: "login".into(),
                group: String::new(),
                uid: "u-1".into(),
                managers: vec!["helm".into()],
                removes: Some(fields.iter().map(field).collect()),
            }]);
            plan.count_deleted_with_data();
            plan
        };
        let plan = adopting(&[("$.data.password", true), ("$.metadata.labels.old", false)]);
        assert_eq!(plan.packages.summary.deleted_with_data, 1);
        assert_eq!(
            render_data_loss(&plan),
            "This deploy deletes data (1):\n  \
             × Secret/login@app  Takes the object over and deletes the value of \
             $.data.password, which the build does not set. If there is no other copy, \
             the value is lost.\n"
        );
        assert!(render_data_loss_markdown(&plan).contains("`$.data.password`"));
        assert_eq!(
            data_loss_reminder(&plan, "deploy").as_deref(),
            Some("This deploy deletes data: Secret/login@app.")
        );
        let two = adopting(&[("$.data", true), ("$.binaryData.a", true)]);
        assert!(render_data_loss(&two).contains("the values of $.data, $.binaryData.a,"));
        let none = adopting(&[("$.metadata.labels.old", false)]);
        assert_eq!(none.packages.summary.deleted_with_data, 0);
        assert!(render_data_loss(&none).is_empty());
    }

    #[test]
    fn a_deploy_that_raises_the_kix_version_says_so() {
        let mut plan = plan_with(Vec::new());
        plan.cluster = "prod".into();
        assert!(kix_raise_reminder(&plan, "deploy").is_none());
        assert!(render_kix_raise(&plan, "deploy").is_empty());
        plan.raises_kix = Some(kix::plan::document::KixRaise {
            last: "0.10.0-rc.8".into(),
            last_deployed_at: Some("2026-11-20T10:00:00Z".into()),
            running: "0.11.0".into(),
            oldest_allowed: "0.11".into(),
        });
        assert_eq!(
            kix_raise_reminder(&plan, "deploy").as_deref(),
            Some(
                "After this deploy, Kix versions older than 0.11 can no longer deploy, roll back, \
                 or garbage-collect cluster prod."
            )
        );
        assert_eq!(
            render_kix_raise(&plan, "deploy"),
            "\nKix version: Cluster prod was last deployed with Kix 0.10.0-rc.8 on 2026-11-20, \
             and this is Kix 0.11.0.\n  After this deploy, Kix versions older than 0.11 can no longer \
             deploy, roll back, or garbage-collect cluster prod. Upgrade Kix to 0.11 or newer \
             in CI, the Kix operator, and anywhere else that deploys this cluster.\n"
        );
        assert!(render_markdown(&plan).starts_with(
            "#### :warning: This deploy raises the cluster's minimum Kix version to 0.11"
        ));
        assert!(
            render_kix_raise(&plan, "rollback")
                .contains("After this rollback, Kix versions older than 0.11")
        );
        plan.raises_kix.as_mut().unwrap().last_deployed_at = None;
        assert!(render_kix_raise(&plan, "deploy").contains("Kix 0.10.0-rc.8, and this is"));
    }

    /// A prune delete that waits for a finalizer is listed with it, and a
    /// controller that is not ready gets a warning. A delete with nothing to
    /// wait for, and a ready controller, add nothing. The plan does not stop.
    #[test]
    fn a_prune_delete_that_waits_says_what_for() {
        let mut plan = plan_with(Vec::new());
        let mut worker = prune_entry("ScaledObject.keda.sh/worker@app", &["finalizer.keda.sh"]);
        worker.controllers = vec![PruneController {
            resource: "Deployment.apps/keda-operator@keda".into(),
            state: PruneControllerState::NotReady,
            detail: Some("0/1 ready".into()),
        }];
        let mut db = prune_entry("Database.kinda.rocks/app-db@apps", &["db.app-db"]);
        db.deleting_since = Some("2026-11-24T15:54:00Z".into());
        db.holds_data = true;
        db.controllers = vec![PruneController {
            resource: "Deployment.apps/db-operator@db".into(),
            state: PruneControllerState::Ready,
            detail: None,
        }];
        plan.prune = Checked::found(vec![worker, db, prune_entry("ConfigMap/plain@app", &[])]);
        let text = render_text(&plan);
        assert!(
            text.contains("2 deletes will wait for finalizers or ongoing deletion:"),
            "{text}"
        );
        assert!(
            text.contains("ScaledObject.keda.sh/worker@app waiting for finalizer.keda.sh"),
            "{text}"
        );
        assert!(
            text.contains(
                "Database.kinda.rocks/app-db@apps already being deleted since \
                 2026-11-24T15:54:00Z, waiting for db.app-db  (holds data)"
            ),
            "{text}"
        );
        assert!(
            !text.contains("waiting for finalizer.keda.sh  (holds data)"),
            "{text}"
        );
        if let Checked::Checked { items } = &mut plan.prune {
            items[1].holds_data_not_declared = true;
        }
        let undeclared = render_text(&plan);
        assert!(
            undeclared.contains("waiting for db.app-db  (may hold data: not declared)"),
            "{undeclared}"
        );
        assert!(!text.contains("ConfigMap/plain@app"), "{text}");
        assert!(
            text.contains(
                "! Controller Deployment.apps/keda-operator@keda is not ready (0/1 ready), so it \
                 cannot remove finalizer.keda.sh from ScaledObject.keda.sh/worker@app. Kix still \
                 allows the deploy, which will fail with `[K2794]` if the finalizer stays past \
                 `--timeout` (3 minutes by default). Get Deployment.apps/keda-operator@keda \
                 running before pruning."
            ),
            "{text}"
        );
        assert!(!text.contains("db-operator"), "{text}");
        assert!(!plan.stops());
        let markdown = render_markdown(&plan);
        assert!(
            markdown.contains("- `ScaledObject.keda.sh/worker@app`: waiting for finalizer.keda.sh"),
            "{markdown}"
        );
        assert!(
            markdown.contains(
                ":warning: Controller Deployment.apps/keda-operator@keda is not ready (0/1 ready)"
            ),
            "{markdown}"
        );

        let mut quiet = plan_with(Vec::new());
        quiet.prune = Checked::found(vec![prune_entry("ConfigMap/plain@app", &[])]);
        assert!(!render_text(&quiet).contains("will wait"));
        assert!(!render_markdown(&quiet).contains("will wait"));
    }

    /// A plan made with `--prune-first` lists the objects it deletes
    /// before any apply, in text and Markdown. A kept orphan is not listed,
    /// and a plan without the flag has no such section.
    #[test]
    fn a_prune_first_plan_lists_what_goes_before_the_applies() {
        let mut plan = plan_with(Vec::new());
        plan.prune = Checked::found(vec![
            PruneEntry::new("Deployment.apps/old@app".into(), PruneFate::Delete, None),
            PruneEntry::new("Namespace/old".into(), PruneFate::KeptNeverPruned, None),
        ]);
        let flags = |prune_first| kix::plan::document::PlanFlags {
            prune: kix::cluster::scheduler::PrunePolicy::Delete,
            reconcile: false,
            force_conflicts: false,
            accept_migrations: false,
            operator_removed: false,
            prune_first,
            only: Vec::new(),
        };
        plan.flags = Some(flags(true));
        let text = render_text(&plan);
        assert!(
            text.contains("`--prune-first` deletes 1 object(s) before applying any changes"),
            "{text}"
        );
        assert!(text.contains("Deployment.apps/old@app"), "{text}");
        assert!(!text.contains("Namespace/old"), "{text}");
        let markdown = render_markdown(&plan);
        assert!(
            markdown.contains("#### Deleted before applying changes (`--prune-first`)"),
            "{markdown}"
        );
        assert!(
            markdown.contains("- `Deployment.apps/old@app`"),
            "{markdown}"
        );

        plan.flags = Some(flags(false));
        assert!(!render_text(&plan).contains("--prune-first"));
        assert!(!render_markdown(&plan).contains("--prune-first"));
    }

    /// A kind whose definition leaves the build while objects of it stay
    /// gets a warning that names them, finalizers included. A kind with no
    /// objects left adds nothing. The plan does not stop.
    #[test]
    fn objects_left_behind_by_a_kind_are_named() {
        let mut plan = plan_with(Vec::new());
        let mut crd = PruneEntry::new(
            "CustomResourceDefinition.apiextensions.k8s.io/challenges.acme.cert-manager.io".into(),
            PruneFate::KeptNeverPruned,
            None,
        );
        crd.left_behind = Some(LeftBehind {
            kind: "Challenge.acme.cert-manager.io".into(),
            count: 22,
            with_finalizers: 1,
            objects: vec![LeftObject {
                resource: "Challenge.acme.cert-manager.io/dns01-1@dnstest".into(),
                finalizers: vec!["acme.cert-manager.io/finalizer".into()],
            }],
        });
        let plain = PruneEntry::new(
            "CustomResourceDefinition.apiextensions.k8s.io/orders.acme.cert-manager.io".into(),
            PruneFate::KeptNeverPruned,
            None,
        );
        plan.prune = Checked::found(vec![crd, plain]);
        plan.flags = Some(kix::plan::document::PlanFlags {
            prune: kix::cluster::scheduler::PrunePolicy::Delete,
            reconcile: false,
            force_conflicts: false,
            accept_migrations: false,
            operator_removed: false,
            prune_first: false,
            only: Vec::new(),
        });
        let text = render_text(&plan);
        assert!(
            text.contains(
                "! CustomResourceDefinition.apiextensions.k8s.io/challenges.acme.cert-manager.io \
                 is no longer in the build, and this prune leaves 22 \
                 Challenge.acme.cert-manager.io objects on the cluster. If this prune removes \
                 the controller for Challenge.acme.cert-manager.io, nothing will clear \
                 finalizers on \
                 those objects or clean up external resources they manage. Kix still allows the \
                 deploy. If you no longer need them, delete them while the controller is still \
                 running, before running `--prune`."
            ),
            "{text}"
        );
        assert!(
            text.contains(
                "    Challenge.acme.cert-manager.io/dns01-1@dnstest (finalizers: \
                 acme.cert-manager.io/finalizer)"
            ),
            "{text}"
        );
        assert!(text.contains("and 21 more"), "{text}");
        assert!(!text.contains("orders.acme"), "{text}");
        assert!(!plan.stops());
        let markdown = render_markdown(&plan);
        assert!(
            markdown.contains(":warning: CustomResourceDefinition.apiextensions.k8s.io/challenges"),
            "{markdown}"
        );
        assert!(
            markdown.contains("- `Challenge.acme.cert-manager.io/dns01-1@dnstest (finalizers:"),
            "{markdown}"
        );

        // A read-only plan has no prune policy and says what a prune would do.
        plan.flags = None;
        let text = render_text(&plan);
        assert!(
            text.contains(
                "is no longer in the build, and `kix deploy --prune` would leave 22 \
                 Challenge.acme.cert-manager.io objects on the cluster. If pruning removes"
            ),
            "{text}"
        );
    }

    /// After a prune, each kind with objects left on the cluster is named
    /// with its objects and how many have finalizers. Nothing left prints
    /// nothing.
    #[test]
    fn a_deploy_says_what_its_prune_left_behind() {
        let left = vec![(
            "CustomResourceDefinition.apiextensions.k8s.io/challenges.acme.cert-manager.io"
                .to_string(),
            LeftBehind {
                kind: "Challenge.acme.cert-manager.io".into(),
                count: 1,
                with_finalizers: 1,
                objects: vec![LeftObject {
                    resource: "Challenge.acme.cert-manager.io/c@app".into(),
                    finalizers: vec!["acme.cert-manager.io/finalizer".into()],
                }],
            },
        )];
        let text = left_behind_after_prune(&left).unwrap();
        assert!(
            text.contains(
                "! CustomResourceDefinition.apiextensions.k8s.io/challenges.acme.cert-manager.io \
                 is no longer in the build, and this prune left 1 \
                 Challenge.acme.cert-manager.io object on the cluster (1 with finalizers). If \
                 this prune removed the controller for Challenge.acme.cert-manager.io, nothing \
                 will clear finalizers on that object or clean up external resources it \
                 manages. If you no longer need it, make sure the controller is running \
                 (deploy it again if needed) and delete it with `kubectl`."
            ),
            "{text}"
        );
        assert!(
            text.contains(
                "    Challenge.acme.cert-manager.io/c@app (finalizers: acme.cert-manager.io/finalizer)"
            ),
            "{text}"
        );
        assert!(left_behind_after_prune(&[]).is_none());
    }

    /// A warning that holds a code fence stays inside the warnings block,
    /// because the block's fence is longer than any run of backticks in it.
    #[test]
    fn a_warning_cannot_close_the_warnings_fence() {
        let mut plan = plan_with(Vec::new());
        plan.warnings = vec![kix::eval::library_record::LibraryRecord {
            message: "before\n```\n# injected heading\n````".to_string(),
            ..Default::default()
        }];
        let text = render_warnings_markdown(&plan);
        let fences: Vec<&str> = text.lines().filter(|l| l.starts_with("```")).collect();
        assert_eq!(fences.first(), Some(&"`````text"), "{text}");
        assert_eq!(fences.last(), Some(&"`````"), "{text}");
        assert!(
            fences[1..fences.len() - 1].iter().all(|f| f.len() < 5),
            "{text}"
        );
    }

    fn drift(managers: &[&str], reverted: bool) -> DriftChange {
        DriftChange {
            resource: "Deployment/web@app".into(),
            path: "$.spec.replicas".into(),
            deployed: Some(serde_json::json!(1)),
            live: Some(serde_json::json!(3)),
            deployed_sha256: None,
            live_sha256: None,
            managers: managers.iter().map(|m| m.to_string()).collect(),
            reverted,
        }
    }

    /// A field another manager owns stops the deploy on an ownership
    /// conflict, unless the plan forces conflicts. A field Kubernetes
    /// records no other owner for is put back.
    #[test]
    fn drift_another_manager_owns_says_the_deploy_stops() {
        let owned = plan_with(vec![drift(&["kubectl-scale"], true)]);
        let text = render_drift_text(&owned);
        assert!(
            text.contains(
                "the deploy writes this object, which stops on a field ownership conflict with kubectl-scale unless run with --force-conflicts"
            ),
            "{text}"
        );
        assert!(render_drift_markdown(&owned).contains("ownership conflict with `kubectl-scale`"));

        let kept = render_drift_text(&plan_with(vec![drift(&["kubectl-scale"], false)]));
        assert!(
            kept.contains("--reconcile stops on a field ownership conflict"),
            "{kept}"
        );

        let mut forced = owned.clone();
        forced.flags = Some(kix::plan::document::PlanFlags {
            only: Vec::new(),
            prune: kix::cluster::scheduler::PrunePolicy::WarnOnly,
            reconcile: false,
            force_conflicts: true,
            accept_migrations: false,
            operator_removed: false,
            prune_first: false,
        });
        let text = render_drift_text(&forced);
        assert!(
            text.contains("the deploy writes this object and restores the deployed value"),
            "{text}"
        );

        let unowned = render_drift_text(&plan_with(vec![drift(&[], true)]));
        assert!(
            unowned.contains("the deploy writes this object and restores the deployed value"),
            "{unowned}"
        );
    }

    #[test]
    fn fields_kubernetes_would_not_keep_are_a_warning() {
        let mut plan = plan_with(Vec::new());
        assert!(!render_text(&plan).contains("would not keep"));
        assert!(!render_markdown(&plan).contains("would not keep"));
        plan.not_kept = vec![
            FieldNotKept {
                resource: "Widget/w@app".into(),
                path: "$.spec.colour".into(),
                change: NotKept::Dropped,
                sent: serde_json::json!("red"),
                stored: None,
            },
            FieldNotKept {
                resource: "Deployment/web@app".into(),
                path: "$.spec.replicas".into(),
                change: NotKept::Changed,
                sent: serde_json::json!(2),
                stored: Some(serde_json::json!(5)),
            },
        ];
        let text = render_text(&plan);
        assert!(
            text.contains("Kubernetes would not keep 2 fields as the build sets them:"),
            "{text}"
        );
        assert!(
            text.contains("Widget/w@app spec.colour dropped (sent \"red\")"),
            "{text}"
        );
        assert!(
            text.contains("Deployment/web@app spec.replicas changed (sent 2, stored 5)"),
            "{text}"
        );
        let markdown = render_markdown(&plan);
        assert!(
            markdown.contains("#### :warning: Kubernetes would not keep these fields"),
            "{markdown}"
        );
        assert!(
            markdown
                .contains("- `Deployment/web@app`: `spec.replicas` changed (sent `2`, stored `5`)"),
            "{markdown}"
        );
        assert!(!plan.stops() && !plan.has_changes());
    }

    #[test]
    fn objects_drift_cannot_judge_are_counted() {
        let mut plan = plan_with(Vec::new());
        assert!(render_drift_text(&plan).is_empty());
        plan.drift_unchecked = 1;
        assert!(
            render_drift_text(&plan)
                .contains("1 object(s) not checked for drift: Kix has no recorded applied hash")
        );
    }

    /// A field an earlier deploy wrote is listed with its record, apart
    /// from the drift.
    #[test]
    fn fields_an_earlier_deploy_wrote_are_listed_with_its_record() {
        let mut plan = plan_with(Vec::new());
        plan.earlier_deploys = vec![kix::plan::document::EarlierDeployChange {
            resource: "ConfigMap/base-cfg@lab".into(),
            path: "$.data.version".into(),
            deployed: Some(serde_json::json!("1")),
            live: Some(serde_json::json!("2")),
            deployed_sha256: None,
            live_sha256: None,
            record: "lab-abc".into(),
            partly_deployed: true,
        }];
        let text = render_text(&plan);
        assert!(!text.contains("Drift:"), "{text}");
        assert!(
            text.contains("ConfigMap/base-cfg@lab data.version: \"2\" live, \"1\" in deployed build, applied by deployment record lab-abc (partial deploy with `--only`)"),
            "{text}"
        );
        assert!(
            render_markdown(&plan)
                .contains("#### Written by earlier unfinished deploys or rollbacks")
        );
    }

    #[test]
    fn a_plan_with_only_says_what_it_leaves() {
        let mut plan = plan_with(Vec::new());
        assert!(!render_text(&plan).contains("Only:"));
        plan.flags = Some(kix::plan::document::PlanFlags {
            prune: kix::cluster::scheduler::PrunePolicy::WarnOnly,
            reconcile: false,
            force_conflicts: false,
            accept_migrations: false,
            operator_removed: false,
            prune_first: false,
            only: vec!["app/web".into()],
        });
        plan.left_alone = Some(kix::plan::document::LeftAlone {
            writes: 3,
            orphans: 1,
        });
        plan.only_needed = vec!["app/db".into()];
        let text = render_text(&plan);
        assert!(
            text.contains("Only: This partial deploy applies 1 selected instance (app/web) and 1 required instance (app/db) in full"),
            "{text}"
        );
        assert!(
            text.contains("4 other resource changes are outside this deploy (3 to create or update, 1 removed from the build). Earlier `--only` runs may already have applied some of them. Run `kix deploy c` to deploy the full build."),
            "{text}"
        );
        let markdown = render_markdown(&plan);
        assert!(
            markdown.starts_with("> This partial deploy applies 1 selected instance (`app/web`)"),
            "{markdown}"
        );
    }

    /// Return a plan in which every section of the object list has an entry.
    fn plan_with_every_section() -> Plan {
        use kix::plan::document::{Conflict, ConflictOwner, UncheckedObject};
        let mut stopped = drift(&["kubectl-scale"], true);
        stopped.resource = "Deployment/api@app".into();
        let mut plan = plan_with(vec![
            stopped,
            drift(&["kubectl-scale"], false),
            drift(&[], true),
            drift(&[], false),
        ]);
        plan.made_by = MadeBy::DryRun;
        plan.drift_unchecked = 2;
        plan.conflicts = Checked::found(vec![Conflict {
            resource: "Deployment/api@app".into(),
            owners: vec![ConflictOwner {
                manager: "kubectl-scale".into(),
                fields: vec![".spec.replicas".into(), ".spec.paused".into()],
            }],
            message: "Apply failed with 1 conflict".into(),
        }]);
        plan.admission = Checked::found(vec![AdmissionRefusal {
            resource: "Service/web@app".into(),
            reason: RefusalReason::WebhookDenied,
            webhook: Some("policy.example.com".into()),
            message: "spec.type is not allowed\nuse ClusterIP".into(),
        }]);
        plan.adopts = Checked::found(vec![Adoption {
            kind: "ConfigMap".into(),
            namespace: "app".into(),
            name: "by-hand".into(),
            group: String::new(),
            uid: "u-1".into(),
            managers: vec!["helm".into(), "kubectl-create".into()],
            removes: Some(vec![
                kix::plan::document::RemovedField {
                    path: "$.data.old-key".into(),
                    managers: vec!["helm".into()],
                    defaulted: false,
                    loses_data: true,
                },
                kix::plan::document::RemovedField {
                    path: "$.data.size".into(),
                    managers: vec!["helm".into()],
                    defaulted: true,
                    loses_data: false,
                },
            ]),
        }]);
        plan.being_deleted = vec![BeingDeleted {
            resource: "PersistentVolumeClaim/data@app".into(),
            since: "2026-11-24T15:54:00Z".into(),
            finalizers: vec!["example.com/hold".into()],
            holds_data: true,
        }];
        plan.not_kept = vec![FieldNotKept {
            resource: "Widget/w@app".into(),
            path: "$.spec.colour".into(),
            change: NotKept::Changed,
            sent: serde_json::json!("red"),
            stored: Some(serde_json::json!("blue")),
        }];
        plan.live_values_kept = vec![kix::plan::document::LiveValueKept {
            resource: "Deployment.apps/api@app".into(),
            path: "$.spec.template.spec.containers[api].env[DB_PASSWORD].value".into(),
        }];
        plan.earlier_deploys = vec![kix::plan::document::EarlierDeployChange {
            resource: "ConfigMap/base-cfg@lab".into(),
            path: "$.data.version".into(),
            deployed: Some(serde_json::json!("1")),
            live: Some(serde_json::json!("2")),
            deployed_sha256: None,
            live_sha256: None,
            record: "lab-abc".into(),
            partly_deployed: false,
        }];
        let mut waits = prune_entry("Database.kinda.rocks/app-db@apps", &["db.app-db"]);
        waits.holds_data = true;
        waits.controllers = vec![PruneController {
            resource: "Deployment.apps/db-operator@db".into(),
            state: PruneControllerState::Missing,
            detail: None,
        }];
        let mut crd = PruneEntry::new(
            "CustomResourceDefinition.apiextensions.k8s.io/widgets.example.com".into(),
            PruneFate::KeptNeverPruned,
            None,
        );
        crd.left_behind = Some(LeftBehind {
            kind: "Widget.example.com".into(),
            count: 2,
            with_finalizers: 0,
            objects: vec![LeftObject {
                resource: "Widget.example.com/one@app".into(),
                finalizers: Vec::new(),
            }],
        });
        plan.prune = Checked::found(vec![
            waits,
            prune_entry("ConfigMap/plain@app", &[]),
            crd,
            PruneEntry::new(
                "ConfigMap/shared@app".into(),
                PruneFate::KeptShared,
                Some("cluster lab also deploys it".into()),
            ),
            PruneEntry::new(
                "ConfigMap/locked@app".into(),
                PruneFate::DeleteRefused,
                Some("denied by policy".into()),
            ),
        ]);
        plan.flags = Some(kix::plan::document::PlanFlags {
            prune: kix::cluster::scheduler::PrunePolicy::Delete,
            reconcile: false,
            force_conflicts: false,
            accept_migrations: false,
            operator_removed: false,
            prune_first: true,
            only: Vec::new(),
        });
        plan.metadata_rewrites = 3;
        plan.not_checked = vec![UncheckedObject {
            resource: "Widget/c@ns".into(),
            reason: UncheckedReason::WebhookNoDryRun,
            because: None,
            detail: "webhook w does not support dry run".into(),
        }];
        plan
    }

    /// The text and the Markdown of a plan hold the same facts about each
    /// object, and the same advice.
    #[test]
    fn every_section_is_in_text_and_markdown() {
        let plan = plan_with_every_section();
        insta::assert_snapshot!("every_section_text", render_text(&plan));
        insta::assert_snapshot!("every_section_markdown", render_markdown(&plan));
    }

    #[test]
    fn a_long_text_drift_shows_the_line_that_differs() {
        let live = serde_json::json!("server {\n  return 200 'old';\n}\n");
        let built = serde_json::json!("server {\n  return 200 'new';\n}\n");
        let (l, b) = compact_pair(Some(&live), Some(&built));
        assert_eq!(l, "line 2: \"return 200 'old';\" (31 bytes)");
        assert_eq!(
            b.as_deref(),
            Some("line 2: \"return 200 'new';\" (31 bytes)")
        );
    }
}
