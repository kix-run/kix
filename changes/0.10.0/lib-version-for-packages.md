+++
kind = "added"
library = ["kix.version", "kix.versionAtLeast", "kix.versionAtMost", "kix.versionOfTag"]
+++
Projects upgrading from a stable Kix release need no changes. If a package written against a 0.10.0 release candidate calls `kix.version.atLeast`, `kix.version.atMost`, or `kix.version.ofTag`, rename those calls to `kix.versionAtLeast`, `kix.versionAtMost`, and `kix.versionOfTag`. Packages and cluster modules can now read `kix.version` for the version of the Kix library (such as `"0.10.0"`), just like cluster definitions. `kix.versionAtLeast`, `kix.versionAtMost`, and `kix.versionOfTag` are now available in packages, cluster definitions, and cluster modules.
