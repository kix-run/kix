//! The objects a deploy writes and deletes, held to the objects its plan
//! shows.
//!
//! A deploy runs the engine plan, a flat list of the build's objects, while
//! people review the package-grouped [`super::PackageDiff`]. `of` joins
//! the two before anything is sent, so `kix plan` and `kix deploy` refuse a
//! build whose package view leaves out an object the deploy would write or
//! delete:
//!
//! - Each write, by object id and the store hash of its file, must be one
//!   the diff lists as added or modified, or the new Activation record, or a
//!   re-apply.
//! - A re-apply is a write of a file whose object hash is that of a file a
//!   build this cluster already ran holds for the same object: the deployed
//!   build, or the closure of a deploy that stopped part way or kept its
//!   orphans. The two files then send the same manifest. `--reconcile` writes
//!   unchanged objects again this way, and a deploy repairs what a stopped
//!   deploy changed. An unchanged Job under `kix.run/rerun` is written
//!   again only if its last run failed. The deploy reads that run when it
//!   runs, so the plan lists the Job as `if_last_run_failed`.
//!   It adds no object and no file those builds lack, so the diff does not
//!   list it; the plan document's `objects` does.
//! - Each delete must be one the diff lists as removed, or, when the plan
//!   read the cluster, one its `prune` section lists.
//!
//! A write's hash comes from its store path, the file's content hash, never
//! from its stamped manifest's annotation. The files of the builds the
//! cluster ran are the manifests of those builds. On a plan without a
//! deployed build they are what the live objects read as
//! ([`crate::cluster::owned_view::kix_owned_manifests_against`]): the build
//! manifest when a revision holds its applied hash and the object still
//! matches it, and otherwise the fields Kix owns on the live object. An
//! old-side manifest with the new file's object hash sends the same
//! manifest, wherever it came from. A re-apply is only a write the diff does
//! not list, and the diff lists every object whose sent manifest differs
//! from the old side, list order included.
//!
//! The plan document lists these objects as `objects` and their [`digest`]
//! as `objects_digest`, and `kix deploy --plan` refuses a deploy whose
//! digest differs from the reviewed plan's.
//!
//! Kix makes some writes that no build file describes, and these are outside
//! the check: the Activation record's lifecycle (created before the first
//! wave, its status, and the older records it supersedes), the
//! `kix.run/activations` stamp the engine puts on unchanged objects, the
//! `--record-annotation` values, the `kix.run/*` stamps on every write, the
//! values a deploy decrypts into a Secret from the SOPS file the Secret's
//! store path names. A write whose immutable field changed is marked
//! `replaced`, and the digest covers that mark, because the delete before
//! its create is part of what a person reviews.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::path::Path;

use crate::cluster::apply::ChangeAction;
use crate::cluster::scheduler::DeployPlan;
use crate::eval::store_graph::{StoreGraph, store_hash};
use crate::manifest::hash::object_hash;
use crate::manifest::types::ResourceId;
use serde_json::Value;

use super::document::{ObjectDelete, ObjectWrite, Objects, WriteChange};
use super::{CLUSTER_LEVEL_KEY, Shown};

/// Verify that every write and delete in `plan` and `deletes` matches an entry
/// in `shown`, and return the [`Objects`] list.
///
/// `graph` is the new build `plan` was made from. `deletes` are the orphans
/// the prune deletes; `listed_deletes` are the orphans the plan's `prune`
/// section lists (empty when the plan did not read the cluster). `old` are the
/// manifests of the builds the cluster ran.
pub(crate) fn of<'a>(
    shown: &Shown,
    graph: &StoreGraph,
    plan: &DeployPlan,
    deletes: &[ResourceId],
    listed_deletes: &[ResourceId],
    old: impl IntoIterator<Item = &'a Value>,
) -> Result<Objects, Unshown> {
    let mut files: HashMap<ResourceId, Vec<&Path>> = HashMap::new();
    for (path, node) in &graph.resources {
        files
            .entry(ResourceId::from_value(&node.manifest))
            .or_default()
            .push(path);
    }
    let ran: HashSet<(ResourceId, String)> = old
        .into_iter()
        .map(|m| (ResourceId::from_value(m), object_hash(m)))
        .collect();

    let mut unshown = Unshown::default();
    let mut writes = Vec::new();
    for node in &plan.nodes {
        let (id, certain) = match (&node.action, &node.rerun) {
            (ChangeAction::Apply(m) | ChangeAction::Replace(m, _), _) => {
                (ResourceId::from_value(m), true)
            }
            (ChangeAction::Skip(id), Some(_)) => (id.clone(), false),
            _ => continue,
        };
        let path = match files.get(&id).map(Vec::as_slice) {
            Some([path]) => *path,
            Some(paths) => {
                unshown.writes.push(format!(
                    "{} (in {} build files)",
                    shown_id(&id),
                    paths.len()
                ));
                continue;
            }
            None => {
                unshown
                    .writes
                    .push(format!("{} (in no build file)", shown_id(&id)));
                continue;
            }
        };
        let hash = store_hash(path);
        let sends = graph
            .resources
            .get(path)
            .map(|node| object_hash(&node.manifest));
        let (package, change) = match shown.writes.get(&(id.clone(), hash.clone())) {
            Some((package, change)) => (package.clone(), *change),
            None if sends.is_some_and(|h| ran.contains(&(id.clone(), h))) => {
                let change = if certain {
                    WriteChange::Reapplied
                } else {
                    WriteChange::IfLastRunFailed
                };
                (owner(graph, path), change)
            }
            None => {
                unshown
                    .writes
                    .push(format!("{} (store hash {hash})", shown_id(&id)));
                continue;
            }
        };
        writes.push(ObjectWrite {
            group: id.group,
            kind: id.kind,
            namespace: id.namespace,
            name: id.name,
            store_hash: hash,
            package,
            change,
            reason: None,
            replaced: node
                .action
                .replace_reason()
                .is_some_and(|r| r.fixed().is_some()),
        });
    }

    let listed_deletes: HashSet<&ResourceId> = listed_deletes.iter().collect();
    let mut removed = Vec::new();
    for id in deletes {
        if shown.deletes.contains_key(id) || listed_deletes.contains(id) {
            removed.push(ObjectDelete {
                group: id.group.clone(),
                kind: id.kind.clone(),
                namespace: id.namespace.clone(),
                name: id.name.clone(),
            });
        } else {
            unshown.deletes.push(shown_id(id));
        }
    }

    if !unshown.writes.is_empty() || !unshown.deletes.is_empty() {
        unshown.writes.sort();
        unshown.deletes.sort();
        return Err(unshown);
    }
    writes.sort();
    removed.sort();
    Ok(Objects {
        writes,
        deletes: removed,
    })
}

/// Compute `sha256:` followed by the hex SHA-256 of the compact JSON
/// `{"writes":[[kind,namespace,name,store_hash,package],...],"deletes":[[kind,namespace,name,group],...]}`
/// of `objects`, with each list sorted by its string arrays in byte order.
/// `serde_json` escapes `"`, `\`, and control characters and writes the rest
/// of the text as UTF-8. A write's `change` is omitted because it describes how
/// the plan displays the write rather than what is written. A write's group is
/// omitted because its store hash already names the file, whose `apiVersion`
/// gives the group.
pub fn digest(objects: &Objects) -> String {
    use sha2::{Digest, Sha256};

    // A replace adds a sixth element, so the digest of a plan without
    // replaces is the one an older Kix computed.
    #[derive(serde::Serialize)]
    struct Canonical<'a> {
        writes: Vec<Vec<&'a str>>,
        deletes: Vec<[&'a str; 4]>,
    }
    let mut canonical = Canonical {
        writes: objects
            .writes
            .iter()
            .map(|w| {
                let mut write = vec![
                    w.kind.as_str(),
                    &w.namespace,
                    &w.name,
                    &w.store_hash,
                    &w.package,
                ];
                if w.replaced {
                    write.push("replace");
                }
                write
            })
            .collect(),
        deletes: objects
            .deletes
            .iter()
            .map(|d| [d.kind.as_str(), &d.namespace, &d.name, &d.group])
            .collect(),
    };
    canonical.writes.sort();
    canonical.deletes.sort();
    let json = serde_json::to_vec(&canonical).expect("strings serialize");
    format!("sha256:{:x}", Sha256::digest(json))
}

/// The objects a deploy would write or delete that its plan does not show.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Unshown {
    pub writes: Vec<String>,
    pub deletes: Vec<String>,
}

/// How many objects of each list an [`Unshown`] error names.
const NAMED: usize = 20;

impl fmt::Display for Unshown {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(
            f,
            "build package index (`kix-packages.json`) and manifest objects disagree"
        )?;
        writeln!(f, "  Nothing was planned or applied.")?;
        writeln!(f)?;
        for (what, list) in [("writes", &self.writes), ("deletes", &self.deletes)] {
            if list.is_empty() {
                continue;
            }
            writeln!(f, "  {what} not shown ({}):", list.len())?;
            for item in list.iter().take(NAMED) {
                writeln!(f, "    {item}")?;
            }
            if list.len() > NAMED {
                writeln!(f, "    and {} more", list.len() - NAMED)?;
            }
        }
        writeln!(f)?;
        writeln!(f, "  Why:")?;
        writeln!(
            f,
            "    The build's `kix-packages.json` does not list every object the build would write, or the plan would delete an object that no package index lists. Kix refuses so the plan cannot hide a write or a delete. This usually happens when a build or bundle was made by another Kix version or edited after it was built."
        )?;
        writeln!(f)?;
        writeln!(f, "  Next:")?;
        write!(
            f,
            "    Build the cluster again with Kix and plan that build."
        )
    }
}

impl std::error::Error for Unshown {}

/// Format `id` for an error message with build-supplied text escaped.
fn shown_id(id: &ResourceId) -> String {
    crate::text::printable_up_to(&id.display_id(), 300)
}

/// Return the key of the package that owns the file at `path`, or
/// [`CLUSTER_LEVEL_KEY`] when unowned.
fn owner(graph: &StoreGraph, path: &Path) -> String {
    let package = graph
        .resource_owner
        .get(path)
        .and_then(|pi| graph.packages.get(pi))
        .or_else(|| graph.packages.get(path));
    match package {
        Some(p) => format!("{}/{}", p.namespace, p.instance_name),
        None => CLUSTER_LEVEL_KEY.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The digest's encoding, written out: a change to it changes every
    /// saved plan's digest.
    #[test]
    fn the_digest_is_of_the_canonical_json() {
        use sha2::{Digest, Sha256};
        let objects = Objects {
            writes: vec![ObjectWrite {
                kind: "ConfigMap".into(),
                namespace: "app".into(),
                name: "a\"b".into(),
                store_hash: "h".into(),
                package: "app/web".into(),
                change: WriteChange::Reapplied,
                group: String::new(),
                reason: None,
                replaced: false,
            }],
            deletes: vec![ObjectDelete {
                kind: "Secret".into(),
                namespace: "_cluster".into(),
                name: "s".into(),
                group: "x.example".into(),
            }],
        };
        let json = r#"{"writes":[["ConfigMap","app","a\"b","h","app/web"]],"deletes":[["Secret","_cluster","s","x.example"]]}"#;
        assert_eq!(
            digest(&objects),
            format!("sha256:{:x}", Sha256::digest(json))
        );
        assert_eq!(digest(&Objects::default()), {
            let empty = r#"{"writes":[],"deletes":[]}"#;
            format!("sha256:{:x}", Sha256::digest(empty))
        });
    }
}
