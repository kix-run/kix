+++
kind = "changed"
+++
An input in `[versions]` of `kix.toml` may now pin a newer version of Kix than the input `kix`. One cluster can try a nightly build or a prerelease while `kix` and every other cluster stay on a release. Kix 0.14 and older refuse such a project, so first move every input, every machine, and CI to this release or later. Every version in a project now also refuses a `kix.toml` setting or a `mkFlake` argument it does not know. Before, versions older than `kix` skipped it without a message.
