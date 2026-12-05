//! Helpers shared by the integration tests.
#![allow(dead_code)]

use std::ops::Deref;
use std::path::Path;

/// A temporary directory that is deleted even when it holds a Kix local store.
///
/// Kix makes the files of its store read-only, as Nix does, so
/// `tempfile::TempDir` cannot delete them. Each test run then left about
/// 175,000 files in the temporary folder. This type makes every directory
/// under it writable before `tempfile` deletes it.
pub struct TempDir(tempfile::TempDir);

/// Create a [`TempDir`]. Use it in place of `tempfile::tempdir()`.
pub fn tempdir() -> TempDir {
    TempDir(tempfile::tempdir().unwrap())
}

impl Deref for TempDir {
    type Target = tempfile::TempDir;

    fn deref(&self) -> &tempfile::TempDir {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        make_writable(self.0.path());
    }
}

/// Give the owner write access to `dir` and every directory under it. It does
/// not follow symbolic links.
fn make_writable(dir: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let Ok(meta) = std::fs::symlink_metadata(dir) else {
        return;
    };
    if !meta.is_dir() {
        return;
    }
    let mut perms = meta.permissions();
    if perms.mode() & 0o700 != 0o700 {
        perms.set_mode(perms.mode() | 0o700);
        let _ = std::fs::set_permissions(dir, perms);
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        make_writable(&entry.path());
    }
}

/// Give `cmd` the Kix cache directory `dir` of its own, so it finds no build
/// that an earlier deploy cached on this machine.
///
/// Kix's local store and Nix's own cache stay the machine's, as a command
/// without this finds them. Both hold content-addressed files that parallel
/// processes share safely. A store and a Nix cache made empty for each test
/// would download every flake input from GitHub again, about 64 MB per
/// command, so the test would depend on the network.
pub fn own_cache<'a>(cmd: &'a mut assert_cmd::Command, dir: &Path) -> &'a mut assert_cmd::Command {
    cmd.env("KIX_STORE_ROOT", kix::eval::store::bundled_store_root())
        .env("NIX_CACHE_HOME", nix_cache_home())
        .env("XDG_CACHE_HOME", dir)
}

/// Return the cache directory Nix uses with this process's environment.
fn nix_cache_home() -> std::path::PathBuf {
    let var = |name: &str| std::env::var_os(name).filter(|v| !v.is_empty());
    if let Some(dir) = var("NIX_CACHE_HOME") {
        return dir.into();
    }
    match var("XDG_CACHE_HOME") {
        Some(dir) => std::path::PathBuf::from(dir).join("nix"),
        None => std::path::PathBuf::from(var("HOME").expect("HOME is set")).join(".cache/nix"),
    }
}

/// Write `contents` to `path` as an executable file.
///
/// Linux refuses to run a file that a process holds open for writing
/// (`ETXTBSY`, "Text file busy"). Test threads start child processes all the
/// time, and a child started while this process held the file open keeps the
/// open file until it runs its own program. A test that ran the file in that
/// moment failed. So this process never opens the file: it writes the
/// contents to a separate temporary file, and a `cp` child process copies
/// them into place and exits before any test runs the file.
pub fn write_executable(path: &Path, contents: impl AsRef<[u8]>) {
    let staged = tempfile::NamedTempFile::new().unwrap();
    std::fs::write(staged.path(), contents).unwrap();
    copy_executable(staged.path(), path);
}

/// Copy the file at `from` to `path` as an executable file, for the reason
/// [`write_executable`] gives.
pub fn copy_executable(from: &Path, path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let status = std::process::Command::new("cp")
        .arg(from)
        .arg(path)
        .status()
        .unwrap();
    assert!(status.success(), "cp {} {}", from.display(), path.display());
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}
