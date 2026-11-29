# `kix upgrade` reads the installed packages from the old Kix, not from the builds

`kix upgrade` decides which change records reach a project from `kix list packages`, run by the version it starts from (`cli/kix-cli/src/commands/upgrade/subprocess.rs`). A resume reuses the saved list. This has two gaps:

- A project's own package that wraps a Kix package, by calling it with changed arguments, has no package id. A data-change record about the wrapped package does not count for that project.
- Ids that change within the range are matched by a rule rather than read. Graduation from `experimental/<name>` to `<name>` is handled by treating both levels as one package.

Option: read the installed packages from the PackageInstance objects in the before and after builds that `kix upgrade` already makes, taking the union. The new build uses the new ids, and the subprocess call and the saved list go away. This does not fix wrappers, which have no id in either build, and a dry run has no new build.
