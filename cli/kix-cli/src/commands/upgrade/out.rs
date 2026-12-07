//! The text `kix upgrade` prints. The wording follows the approved output
//! design for the command, so change it there first.

use std::collections::BTreeMap;

use kix::changes::Kind;
use kix::version::Version;

use super::compare::{Change, ObjectChange};
use super::plan::{self, Applying};

/// The width prose is wrapped to.
const WIDTH: usize = 76;

/// Join `items` with commas.
pub fn list<S: AsRef<str>>(items: &[S]) -> String {
    items
        .iter()
        .map(|s| s.as_ref())
        .collect::<Vec<_>>()
        .join(", ")
}

/// The most package names Kix prints for one change record.
const PACKAGES_SHOWN: usize = 5;

/// Return the packages a change record names, for its heading. A long list
/// shows the packages the project's clusters use, up to [`PACKAGES_SHOWN`],
/// and counts the rest.
pub fn packages(a: &Applying) -> String {
    let all = &a.record.packages;
    if all.len() <= PACKAGES_SHOWN {
        return list(all);
    }
    let shown: Vec<&String> = a.packages_in_use.iter().take(PACKAGES_SHOWN).collect();
    if shown.is_empty() {
        return format!("{} packages", all.len());
    }
    format!("{}, and {} more", list(&shown), all.len() - shown.len())
}

/// Join `items` with commas and a final "and".
pub fn and_list<S: AsRef<str>>(items: &[S]) -> String {
    let items: Vec<&str> = items.iter().map(|s| s.as_ref()).collect();
    match items.as_slice() {
        [] => String::new(),
        [one] => one.to_string(),
        [a, b] => format!("{a} and {b}"),
        [rest @ .., last] => format!("{}, and {last}", rest.join(", ")),
    }
}

/// Wrap `text` to [`WIDTH`]: the first line starts with `first`, and the
/// lines after it with `indent` spaces.
pub fn wrap(first: &str, indent: usize, text: &str) -> Vec<String> {
    let mut lines = Vec::new();
    let mut line = first.to_string();
    let mut empty = first.trim().is_empty();
    for word in text.split_whitespace() {
        if !empty && line.len() + 1 + word.len() > WIDTH {
            lines.push(line);
            line = " ".repeat(indent);
            empty = true;
        }
        if !empty {
            line.push(' ');
        }
        line.push_str(word);
        empty = false;
    }
    lines.push(line);
    lines
}

/// Return the lines of one release note, indented by `indent`, wrapped, and
/// followed by what the reader must do about it.
pub fn note(a: &Applying, indent: usize, preview: bool) -> Vec<String> {
    let r = &a.record;
    let mut paren = a.release.release();
    if r.touches_data {
        paren.push_str(", moves stored data");
    }
    for cve in &r.cve {
        paren.push_str(&format!(", {cve}"));
    }
    let head = if r.packages.is_empty() {
        format!("[{}] ({paren}):", a.reference())
    } else {
        format!("[{}] {} ({paren}):", a.reference(), packages(a))
    };
    let mut lines = wrap(
        &format!("{}{head}", gutter(indent, a.names_package_in_use())),
        indent + 2,
        &r.body,
    );
    let more = " ".repeat(indent + 2);
    if r.kind == Kind::Security
        && let Some(workaround) = &r.workaround
    {
        lines.extend(wrap(
            &format!("{more}Without upgrading:"),
            indent + 2,
            workaround,
        ));
    }
    if preview && r.kind == Kind::Silent && r.touches_data && a.touches_project {
        lines.push(format!(
            "{more}Requires `kix upgrade --acknowledge {}` before `kix deploy`.",
            a.reference()
        ));
    }
    if !r.cli.is_empty() {
        let cli = crate::cli::command();
        for c in &r.cli {
            if super::search::needle(c, r.kind, &cli).is_some() {
                lines.push(format!("{more}Check scripts and CI for `{c}`."));
            }
        }
    }
    if r.required_stop {
        lines.push(format!(
            "{more}Every cluster must deploy Kix {} before upgrading further.",
            a.release.release()
        ));
    }
    if r.older_cannot_read {
        lines.extend(wrap(
            &more,
            indent + 2,
            &format!(
                "After Kix {release} or newer deploys a cluster, Kix versions older than {release} cannot read that cluster (even `kix plan` fails). Upgrade Kix in CI, the Kix operator, and anywhere else that connects to it.",
                release = a.release.release()
            ),
        ));
    }
    lines
}

/// Return the indent of a note's first line, with a `*` in it when the
/// note names a package the project's clusters use.
fn gutter(indent: usize, marked: bool) -> String {
    if marked && indent >= 2 {
        format!("{}* ", " ".repeat(indent - 2))
    } else {
        " ".repeat(indent)
    }
}

/// Return whether Kix lists `a` one by one: a breaking, security, or
/// upgrade note, a release every cluster must deploy, or cluster state that
/// older Kix cannot read.
fn is_listed(a: &Applying) -> bool {
    a.record.required_stop
        || a.record.older_cannot_read
        || matches!(
            a.record.kind,
            Kind::Error | Kind::Silent | Kind::Note | Kind::Security
        )
}

/// The changes Kix lists one by one.
pub fn listed(applying: &[Applying]) -> Vec<&Applying> {
    applying.iter().filter(|a| is_listed(a)).collect()
}

/// The groups listed notes are shown under, in the order they are printed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Group {
    /// Cluster state that older Kix cannot read. It decides the order in
    /// which a person upgrades every Kix that uses the clusters, so it comes
    /// first, whatever the record's kind.
    OlderCannotRead,
    Config,
    Command,
    Behavior,
    Security,
    Notes,
}

/// Return the group a listed note is shown under. An error record that
/// [cannot fail a build](plan::can_fail_build) is shown as a command
/// change. A required stop of a minor kind is shown with the upgrade notes.
fn group(a: &Applying) -> Group {
    if a.record.older_cannot_read {
        return Group::OlderCannotRead;
    }
    match a.record.kind {
        Kind::Error if plan::can_fail_build(&a.record) => Group::Config,
        Kind::Error => Group::Command,
        Kind::Silent => Group::Behavior,
        Kind::Security => Group::Security,
        Kind::Note | Kind::Added | Kind::Changed | Kind::Fixed => Group::Notes,
    }
}

/// Return the legend for the `*` mark, or `None` when no listed note names
/// a package the project's clusters use.
pub fn legend(applying: &[Applying]) -> Option<String> {
    listed(applying)
        .iter()
        .any(|a| a.names_package_in_use())
        .then(|| "  * package used in this project".to_string())
}

/// Return the release notes grouped by what the reader must do, then the
/// count of the minor changes Kix does not list.
pub fn notes(applying: &[Applying], preview: bool, from: &Version, to: &Version) -> Vec<String> {
    let groups = [
        (
            Group::OlderCannotRead,
            "Cluster state unreadable by older Kix (upgrade CI and the Kix operator):",
            "Cluster state unreadable by older Kix:",
        ),
        (
            Group::Config,
            "Config changes (the build fails if your clusters are affected):",
            "Config changes required:",
        ),
        (
            Group::Command,
            "Command changes (check scripts and CI):",
            "Command changes (check scripts and CI):",
        ),
        (
            Group::Behavior,
            "Behavior & data changes (builds cleanly; review before deploy if your clusters are affected):",
            "Behavior & data changes:",
        ),
        (
            Group::Security,
            "Security fixes (builds cleanly, recommended for this upgrade):",
            "Security fixes:",
        ),
        (Group::Notes, "Notes:", "Notes:"),
    ];
    let mut lines = Vec::new();
    for (kind, in_preview, in_run) in groups {
        let of: Vec<&Applying> = listed(applying)
            .into_iter()
            .filter(|a| group(a) == kind)
            .collect();
        if of.is_empty() {
            continue;
        }
        if preview && !lines.is_empty() {
            lines.push(String::new());
        }
        lines.push(format!("  {}", if preview { in_preview } else { in_run }));
        for a in of {
            lines.extend(note(a, 4, preview));
        }
    }
    let minor = applying.len() - listed(applying).len();
    if minor > 0 {
        if !lines.is_empty() {
            lines.push(String::new());
        }
        let (from, to) = (from.release(), to.release());
        lines.push(if minor == 1 {
            format!(
                "  1 minor feature or bugfix change between {from} and {to} is not shown (see CHANGELOG.md)."
            )
        } else {
            format!(
                "  {minor} minor feature and bugfix changes between {from} and {to} are not shown (see CHANGELOG.md)."
            )
        });
    }
    lines
}

/// Return the preview's paragraph about releases with no release notes.
pub fn without_notes_paragraph(versions: &[String]) -> Vec<String> {
    let text = match versions {
        [one] => format!(
            "Release {one} predated structured release notes, so Kix cannot check which changes affect this project. Read CHANGELOG.md for {one} before upgrading."
        ),
        _ => format!(
            "Releases {} through {} predated structured release notes, so Kix cannot check which changes affect this project. Read CHANGELOG.md for {} before upgrading.",
            versions.first().map(String::as_str).unwrap_or_default(),
            versions.last().map(String::as_str).unwrap_or_default(),
            and_list(versions)
        ),
    };
    wrap("", 0, &text)
}

/// Return the run's line about releases with no release notes, printed on
/// the first run of an upgrade only.
pub fn without_notes_line(versions: &[String]) -> String {
    match versions {
        [one] => format!("Note: Kix {one} has no release notes; see CHANGELOG.md."),
        _ => format!(
            "Note: Kix {} through {} have no release notes; see CHANGELOG.md.",
            versions.first().map(String::as_str).unwrap_or_default(),
            versions.last().map(String::as_str).unwrap_or_default()
        ),
    }
}

/// What a build phase line says about the clusters that failed.
pub enum Failed<'a> {
    /// The first try of the target: only the names.
    Names(&'a [String]),
    /// A step or the baseline: how many of how many failed.
    Count(&'a [String], usize),
}

/// Return the build phase line.
pub fn build_line(
    count: usize,
    version: &Version,
    current: bool,
    names: Option<&[String]>,
    failed: Option<Failed>,
) -> String {
    let clusters = if count == 1 { "cluster" } else { "clusters" };
    let mut line = format!(
        "Building {count} {clusters} with {}Kix {}",
        if current { "current " } else { "" },
        version.release()
    );
    if let Some(names) = names {
        line.push_str(&format!(" ({})", list(names)));
    }
    line.push_str("... ");
    match failed {
        None => line.push_str("ok"),
        Some(Failed::Names(names)) => line.push_str(&format!("failed ({})", list(names))),
        Some(Failed::Count(names, total)) => line.push_str(&format!(
            "failed ({} of {total} failed: {})",
            names.len(),
            list(names)
        )),
    }
    line
}

/// Return the useful end of a failed build's output: from the last line
/// that starts with `error:`, once miette's `│` gutter is removed, to the
/// end. Without such a line, return the last 15 lines.
pub fn excerpt(output: &str) -> Vec<String> {
    let clean: Vec<String> = output
        .lines()
        .map(|l| {
            let t = l.trim_start();
            match t.strip_prefix('│') {
                Some(rest) => rest.strip_prefix(' ').unwrap_or(rest).to_string(),
                None => l.to_string(),
            }
        })
        .collect();
    let start = clean
        .iter()
        .rposition(|l| l.trim_start().starts_with("error:"))
        .unwrap_or_else(|| clean.len().saturating_sub(15));
    let mut out: Vec<String> = clean[start..]
        .iter()
        .map(|l| l.trim_end().to_string())
        .collect();
    if let Some(first) = out.first_mut() {
        *first = first.trim_start().to_string();
    }
    while out.last().is_some_and(|l| l.trim().is_empty()) {
        out.pop();
    }
    out
}

/// Return a manifest change line, such as `~ Deployment/web@shop (web)`.
pub fn change_line(c: &ObjectChange) -> String {
    let sign = match c.change {
        Change::Added => '+',
        Change::Changed => '~',
        Change::Removed => '-',
    };
    let mut line = format!("{sign} {}", c.id);
    if let Some(p) = &c.package {
        line.push_str(&format!(" ({p})"));
    }
    if let Some(label) = &c.review {
        line.push_str(&format!(" [review: {label}]"));
    }
    line
}

/// Return the lines for one cluster's changes, in the order added,
/// changed, removed.
pub fn change_lines(changes: &[ObjectChange]) -> Vec<String> {
    let mut lines = Vec::new();
    for change in [Change::Added, Change::Changed, Change::Removed] {
        lines.extend(
            changes
                .iter()
                .filter(|c| c.change == change)
                .map(change_line),
        );
    }
    lines
}

fn plural(kind: &str) -> String {
    if kind.ends_with("TLS") {
        kind.to_string()
    } else if let Some(stem) = kind.strip_suffix('y') {
        format!("{stem}ies")
    } else if kind.ends_with('s') {
        format!("{kind}es")
    } else {
        format!("{kind}s")
    }
}

fn in_clusters(clusters: &[String]) -> String {
    if clusters.len() == 1 {
        format!("cluster {}", clusters[0])
    } else {
        format!("clusters {}", list(clusters))
    }
}

/// The changes the review list names.
#[derive(Default)]
pub struct Review {
    /// Sensitive objects, by label and the ids of the objects, with the
    /// clusters they changed in.
    pub sensitive: BTreeMap<(String, Vec<String>), Vec<String>>,
    /// How many objects changed, over every cluster.
    pub changed: usize,
    /// The clusters any object changed in.
    pub changed_clusters: Vec<String>,
}

impl Review {
    /// Add one cluster's changes.
    pub fn add(&mut self, cluster: &str, changes: &[ObjectChange]) {
        let mut by_label: BTreeMap<String, Vec<String>> = BTreeMap::new();
        for c in changes {
            if let Some(label) = &c.review {
                by_label
                    .entry(label.clone())
                    .or_default()
                    .push(c.id.clone());
            }
        }
        for (label, ids) in by_label {
            self.sensitive
                .entry((label, ids))
                .or_default()
                .push(cluster.to_string());
        }
        if !changes.is_empty() {
            self.changed += changes.len();
            self.changed_clusters.push(cluster.to_string());
        }
    }

    /// Return the review items for sensitive and changed objects.
    pub fn items(&self) -> Vec<Vec<String>> {
        let mut items = Vec::new();
        for ((label, ids), clusters) in &self.sensitive {
            let what = if ids.len() == 1 {
                format!("1 {label}")
            } else {
                format!("{} {}", ids.len(), plural(label))
            };
            items.push(wrap_item(&format!(
                "{what} changed in {} ({}).",
                in_clusters(clusters),
                list(ids)
            )));
        }
        if self.changed > 0 {
            let what = if self.changed == 1 {
                "1 object".to_string()
            } else {
                format!("{} objects", self.changed)
            };
            let command = match self.changed_clusters.as_slice() {
                [one] => format!("kix plan {one}"),
                _ => "kix plan <cluster>".to_string(),
            };
            items.push(wrap_item(&format!(
                "{what} changed in {}; read the changes above, or run `{command}`, before you deploy.",
                in_clusters(&self.changed_clusters)
            )));
        }
        items
    }
}

/// Mark the lines of one review item; [`numbered`] adds the number.
fn wrap_item(text: &str) -> Vec<String> {
    wrap("", 5, text)
}

/// Return review items as a numbered list.
pub fn numbered(items: &[Vec<String>]) -> Vec<String> {
    let mut out = Vec::new();
    for (n, item) in items.iter().enumerate() {
        for (i, line) in item.iter().enumerate() {
            if i == 0 {
                out.push(format!("  {}. {line}", n + 1));
            } else {
                out.push(line.clone());
            }
        }
    }
    out
}

/// Return the review item for a change with no build error that keeps
/// stored data as it is.
pub fn silent_item(a: &Applying) -> Vec<String> {
    let text = if a.record.packages.is_empty() {
        format!(
            "[{}] changes runtime behavior; review the release note above before deploying.",
            a.reference()
        )
    } else {
        format!(
            "[{}] changes runtime behavior in {}; review the release note above before deploying.",
            a.reference(),
            packages(a)
        )
    };
    wrap_item(&text)
}

/// Return the review item for a change that moves stored data.
pub fn data_item(a: &Applying) -> Vec<String> {
    let first = if a.record.packages.is_empty() {
        format!(
            "[{}] moves stored data. Once you are ready for the",
            a.reference()
        )
    } else {
        format!(
            "[{}] moves stored data in {}. Once you are ready for the",
            a.reference(),
            packages(a)
        )
    };
    vec![
        first,
        "     migration, unblock deploy with:".to_string(),
        format!("       kix upgrade --acknowledge {}", a.reference()),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Cluster state that older Kix cannot read is listed first, before
    /// config changes, whatever the record's kind.
    #[test]
    fn state_older_kix_cannot_read_comes_first() {
        use super::super::plan::tests::record;
        let applying = |name: &str, text: &str| Applying {
            release: "0.12.0".parse().unwrap(),
            record: record(name, text),
            packages_in_use: Vec::new(),
            touches_project: true,
        };
        let all = [
            applying(
                "rename",
                "+++\nkind = \"error\"\nid = \"K0001\"\n+++\nRenamed.\n",
            ),
            applying(
                "revisions",
                "+++\nkind = \"note\"\nstate = true\nolder-cannot-read = true\n+++\nNew format.\n",
            ),
            applying("feature", "+++\nkind = \"added\"\n+++\nNew.\n"),
        ];
        let (from, to) = ("0.11.0".parse().unwrap(), "0.12.0".parse().unwrap());
        assert_eq!(
            notes(&all, false, &from, &to),
            [
                "  Cluster state unreadable by older Kix:",
                "    [revisions] (0.12.0): New format.",
                "      After Kix 0.12.0 or newer deploys a cluster, Kix versions older than",
                "      0.12.0 cannot read that cluster (even `kix plan` fails). Upgrade Kix",
                "      in CI, the Kix operator, and anywhere else that connects to it.",
                "  Config changes required:",
                "    [K0001] (0.12.0): Renamed.",
                "",
                "  1 minor feature or bugfix change between 0.11.0 and 0.12.0 is not shown (see CHANGELOG.md).",
            ]
        );
        // A record of a minor kind with the flag is listed too.
        let added = applying(
            "kept",
            "+++\nkind = \"added\"\nstate = true\nolder-cannot-read = true\n+++\nKept.\n",
        );
        assert_eq!(listed(std::slice::from_ref(&added)).len(), 1);
        let preview = notes(std::slice::from_ref(&added), true, &from, &to);
        assert!(
            preview[0].starts_with("  Cluster state unreadable by older Kix"),
            "{preview:?}"
        );
    }

    /// A record that names many packages lists the ones in use and counts
    /// the rest. A short list is printed whole.
    #[test]
    fn a_long_package_list_shows_the_packages_in_use() {
        use super::super::plan::tests::record;
        use std::collections::BTreeSet;
        let names: Vec<String> = (1..=66).map(|n| format!("\"pkg{n}\"")).collect();
        let many = record(
            "levels",
            &format!(
                "+++\nkind = \"error\"\nid = \"K0549\"\npackages = [{}]\n+++\nMoved.\n",
                names.join(", ")
            ),
        );
        let applying = |rec: &kix::changes::Record, in_use: &[&str]| {
            let in_use: BTreeSet<String> = in_use.iter().map(|s| s.to_string()).collect();
            Applying {
                release: "0.10.0".parse().unwrap(),
                record: rec.clone(),
                packages_in_use: super::super::plan::packages_in_use(rec, Some(&in_use)),
                touches_project: true,
            }
        };
        assert_eq!(
            packages(&applying(&many, &["pkg7", "pkg2"])),
            "pkg2, pkg7, and 64 more"
        );
        assert_eq!(packages(&applying(&many, &[])), "66 packages");

        let few = record(
            "few",
            "+++\nkind = \"silent\"\npackages = [\"echo\", \"redis\"]\n+++\nChanged.\n",
        );
        assert_eq!(packages(&applying(&few, &[])), "echo, redis");
    }

    #[test]
    fn excerpt_keeps_the_last_error_and_drops_the_gutter() {
        let output = "warning: Git tree is dirty\nwarning: x\nError:   × failed to build cluster\n  │ error: The option `a` does not exist.\n  │        Did you mean `b`?\n  │ \n";
        assert_eq!(
            excerpt(output),
            [
                "error: The option `a` does not exist.",
                "       Did you mean `b`?"
            ]
        );
        let plain: String = (1..=20).map(|n| format!("line {n}\n")).collect();
        let got = excerpt(&plain);
        assert_eq!(got.len(), 15);
        assert_eq!(got[0], "line 6");
    }

    #[test]
    fn lists_and_wrapping() {
        assert_eq!(and_list(&["a"]), "a");
        assert_eq!(and_list(&["a", "b"]), "a and b");
        assert_eq!(and_list(&["a", "b", "c"]), "a, b, and c");
        let lines = wrap("  [K1] x (0.1.0):", 4, &"word ".repeat(30));
        assert!(lines.iter().all(|l| l.len() <= WIDTH), "{lines:?}");
        assert!(lines[1].starts_with("    word"));
        assert_eq!(plural("NetworkPolicy"), "NetworkPolicies");
        assert_eq!(plural("Secret"), "Secrets");
        assert_eq!(plural("Ingress TLS"), "Ingress TLS");
    }

    #[test]
    fn build_lines_follow_the_design() {
        let v: Version = "0.10.0".parse().unwrap();
        let names = vec!["prod".to_string(), "dev".to_string()];
        assert_eq!(
            build_line(2, &v, true, Some(&names), None),
            "Building 2 clusters with current Kix 0.10.0 (prod, dev)... ok"
        );
        let failed = vec!["dev".to_string()];
        assert_eq!(
            build_line(2, &v, false, None, Some(Failed::Names(&failed))),
            "Building 2 clusters with Kix 0.10.0... failed (dev)"
        );
        assert_eq!(
            build_line(2, &v, false, None, Some(Failed::Count(&failed, 2))),
            "Building 2 clusters with Kix 0.10.0... failed (1 of 2 failed: dev)"
        );
    }
}
