//! Check an output directory before a command replaces it.
//!
//! `kix export` and `kix snapshot` delete their output directory before they
//! write a new one, so stale files do not survive into the next read. Because
//! `--out` is user input, they first check that the directory holds only what
//! the command itself writes.

use std::fs;
use std::path::{Path, PathBuf};

use miette::{IntoDiagnostic, Result};

/// Return the first entry under `dir` that the command would not have
/// written, or `None` when `dir` holds only subdirectories, `.yaml` files,
/// and the files `top_files` names at its top level.
pub(crate) fn first_foreign_entry(dir: &Path, top_files: &[&str]) -> Result<Option<PathBuf>> {
    first_foreign_below(dir, top_files)
}

fn first_foreign_below(dir: &Path, top_files: &[&str]) -> Result<Option<PathBuf>> {
    for entry in fs::read_dir(dir).into_diagnostic()? {
        let entry = entry.into_diagnostic()?;
        let path = entry.path();
        let file_type = entry.file_type().into_diagnostic()?;

        // Refuse symlinks rather than following them outside the directory.
        if file_type.is_symlink() {
            return Ok(Some(path));
        }
        if file_type.is_dir() {
            if let Some(found) = first_foreign_below(&path, &[])? {
                return Ok(Some(found));
            }
            continue;
        }
        let named = entry
            .file_name()
            .to_str()
            .is_some_and(|name| top_files.contains(&name));
        if !named && path.extension().and_then(|e| e.to_str()) != Some("yaml") {
            return Ok(Some(path));
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_tree_of_yaml_is_recognised_as_a_previous_export() {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir_all(dir.path().join("apps")).unwrap();
        fs::write(
            dir.path().join("apps/Deployment-web.yaml"),
            "kind: Deployment\n",
        )
        .unwrap();
        fs::create_dir_all(dir.path().join("_cluster")).unwrap();
        fs::write(
            dir.path().join("_cluster/Namespace-apps.yaml"),
            "kind: Namespace\n",
        )
        .unwrap();

        assert!(first_foreign_entry(dir.path(), &[]).unwrap().is_none());
    }

    #[test]
    fn anything_else_stops_the_overwrite() {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir_all(dir.path().join("apps")).unwrap();
        fs::write(
            dir.path().join("apps/Deployment-web.yaml"),
            "kind: Deployment\n",
        )
        .unwrap();
        fs::write(dir.path().join("apps/notes.md"), "mine\n").unwrap();

        let found = first_foreign_entry(dir.path(), &[])
            .unwrap()
            .expect("must refuse");
        assert!(found.ends_with("notes.md"));
    }

    /// A file the command writes at the top level is its own there and
    /// nowhere else.
    #[test]
    fn a_named_top_level_file_is_allowed_only_at_the_top() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("README.md"), "# Cluster Snapshot\n").unwrap();
        assert!(
            first_foreign_entry(dir.path(), &["README.md"])
                .unwrap()
                .is_none()
        );

        fs::create_dir_all(dir.path().join("apps")).unwrap();
        fs::write(dir.path().join("apps/README.md"), "mine\n").unwrap();
        let found = first_foreign_entry(dir.path(), &["README.md"])
            .unwrap()
            .expect("must refuse");
        assert!(found.ends_with("apps/README.md"));
    }

    #[cfg(unix)]
    #[test]
    fn a_symlink_stops_the_overwrite_without_being_followed() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("Namespace-apps.yaml"), "kind: Namespace\n").unwrap();
        std::os::unix::fs::symlink("/etc", dir.path().join("link")).unwrap();

        let found = first_foreign_entry(dir.path(), &[])
            .unwrap()
            .expect("must refuse");
        assert!(found.ends_with("link"));
    }
}
