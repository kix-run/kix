+++
kind = "added"
library = ["kix.version", "kix.versionAtLeast", "kix.versionAtMost", "kix.versionOfTag"]
+++
Packages and cluster modules can now read the version of the Kix library that evaluates them as `kix.version`, a string such as `"0.10.0"`, which cluster functions could already read. Use it when the `[versions]` table builds some clusters with one version of Kix and some with another, and a package or cluster definition they share must work with both. Compare it with `kix.versionAtLeast`, which sorts a prerelease such as `"0.10.0-rc.8"` before `"0.10.0"`, unlike `lib.versionAtLeast`. The version comparisons are now `kix.versionAtLeast`, `kix.versionAtMost`, and `kix.versionOfTag` in packages and in cluster definitions. A package written against a 0.10.0 release candidate that calls `kix.version.atLeast`, `kix.version.atMost`, or `kix.version.ofTag` must use the new names.
