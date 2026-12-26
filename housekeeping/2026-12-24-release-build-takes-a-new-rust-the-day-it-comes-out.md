# 2026-12-24 · `.github/workflows/cli-tests.yml` · The Linux release build takes a new Rust the day it comes out, but its linker wrapper only from a weekly update.

The `build` job installs Rust with `toolchain: stable`, so a new Rust arrives by
itself. The version of `cargo-zigbuild` comes from the pinned `install-action`,
which Dependabot moves once a week and at least 7 days late. Rust 1.101.0 passes
the linker flag `-mfix-cortex-a53-843419`, which `cargo-zigbuild` 0.24.1 does not
know, so the build for `aarch64-unknown-linux-musl` failed on the pull request
for release 0.15.0. Only release pull requests and nightlies run this job, so the
failure shows up when someone wants to release. Naming the Rust version in the
workflow would make both move in a pull request, at the cost of one more version
to update.
