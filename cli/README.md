# Kix CLI

The Rust CLI for Kix evaluates Nix-defined Kubernetes clusters, diffs against live state, and deploys in dependency order with server-side apply. Users run `kix`, never raw `nix`.

## Workspace

```
kix-core/        library: eval, project config, manifest handling; no Kubernetes client, no C code
kix/             library (`kix-lib`): cluster operations, planning, plan files, releases, pins
kix-container/   library: the seekable zstd container bundles and plan files share
kix-bundle/      library: bundles, a build as one file, read without Nix
kix-cli/         binary: clap CLI, command dispatch, plan display
kix-operator/    binary: kube-rs controller watching Activation CRs
runtime/         Kix runtime assembly (runtime.nix, assemble.py, legal.py, without-nix.sh, nix-builder.sh)
fuzz/            cargo-fuzz targets for the bundle and plan file readers (own workspace)
```

`kix-core` (lib name `kix_core`) holds everything that needs no Kubernetes
client: `eval`, `manifest`, `build_source`, `project`, `library`, `runtime`,
`system_nix`, `legacy_domain`, `text`, `yaml`, and `version`. Its dependency
tree has no kube, tokio, reqwest, ring, zstd, or any crate that links C code,
so a program that only evaluates projects or reads manifests depends on it
alone. `kix` re-exports each of its modules under the same path, so
`kix::eval` and `kix_core::eval` are the same module and callers of `kix`
see no difference. Two modules take Kubernetes client types for a few
functions, and `kix` wraps them: `kix::manifest` adds
`lifecycle::lifecycle_of_live` and `types::to_manifest_value`, and
`kix::legacy_domain` adds `check_discovery` and the `migrate` module. Each
wrapper starts with `pub use kix_core::<module>::*`. A crate-private item
in `kix-core` that `kix` needs must be `pub`. Fixtures the two crates' tests
share (`eval::fixtures`, and the `#[cfg(test)]` keys) sit behind
`kix-core`'s `test-util` feature, which `kix`'s `test-util` turns on.
`kix/tests/package_test.rs` checks that each crate builds from its own
directory alone.

An integration test that points `XDG_CACHE_HOME` or `KIX_STORE_ROOT` at a
temporary directory must create it with `common::tempdir()`
(`kix-cli/tests/common/mod.rs`), not `tempfile::tempdir()`. Kix makes its
local store read-only, so `tempfile` cannot delete it, and every run would
leave about 175,000 files in the temporary folder.

Both binaries depend on `kix`, and `kix-cli` on `kix-bundle`, which is
built on `kix` as any other user of the library would be. `kix` knows
nothing of bundles: a bundle reaches it as a `CarriedBuild`. Both `kix`
(for `plan::file`) and `kix-bundle` build on `kix-container`, which knows
frames, the seek table, caps, and hashing, and nothing of store paths or
plans. Kix Enterprise depends on `kix` and `kix-bundle` by git rev and
reads plan files through `kix::plan::file`.

Each format exposes its caps (`LIMITS`), its `FORMAT`, and its files
through the `kix_container::Files` trait (`PlanFile` and `OpenBundle`):
each file's name, one path component, and its bytes read and checked
against that name. `kix inspect` reads the header's format with
`kix_container::format_of` under the widest caps of the two formats
(`Limits::widest`), then hands the file to that format's reader, and
writes `--unpack` through `Files`, so it has no parser, hash check, or cap
of its own.

### Bundle acceptance checks

- `kix bundle` reads back what it writes and refuses it unless the bundle's
  graph equals the result directory's graph (`result_dir` aside).
  `every_test_cluster_bundles` in `kix-cli/tests/commands_test.rs` bundles
  every cluster `kix list clusters` names; it is ignored by default (about
  10 minutes):
  `cargo test -p kix-cli --test commands_test -- --ignored every_test_cluster_bundles`.
- `kix-bundle/tests/plan_bound.rs` changes honest bundles
  (`kix-bundle/tests/fixtures/`) at random and checks that each is refused
  or deploys exactly the objects its plan document shows. It reaches the
  planner through `kix::plan::fixtures` (the `test-util` feature). It runs 256
  cases by default; pass `PROPTEST_CASES=20000 cargo test -p kix-bundle --release --test plan_bound`
  for a long run.
- `fuzz/` holds libFuzzer targets for `PathsChecked::read` (held to a bound
  on the bytes it allocates, `kix_fuzz::check_paths`), `Bundle::read`, and
  `PlanFile::verify` with every shown manifest read (`kixplan_read`, held to
  `kix_fuzz::PLAN_HOLD_BYTES`), each on files as uploaded and on frames the
  fuzzer changes decompressed (`*_frames`). Seed the plan file targets from
  `kix/tests/fixtures/plan.kixplan`. They build on stable rustc without a
  sanitizer: `cd fuzz && RUSTC_BOOTSTRAP=1 cargo fuzz build -s none -O`, seed
  with `./seed.py <bundle>... seeds` (`kix bundle` of the test clusters), and
  run with `cargo fuzz run -s none -O <target> seeds/raw` (or `seeds/frames`)
  `-- -fork=4 -max_total_time=300 -max_len=2500000 -rss_limit_mb=4096`.
- `.github/workflows/bundle-checks.yml` runs each fuzz target on pull
  requests that change the bundle code (20 seconds per target), and weekly
  (two minutes per target). `.github/workflows/package-checks.yml` runs
  `every_test_cluster_bundles` and `flake_checks_evaluate_with_helm` on pull
  requests that change `kix/`, `clusters/`, the flake, or the bundle code,
  and weekly. Every release pull request runs both workflows.

### Compatibility checks

- `kix-cli/src/cli_surface.rs` snapshots every visible command and its
  arguments into `kix-cli/tests/snapshots/cli_surface.snap`: flag names,
  positional names, whether an argument takes a value or is required, and
  enum values. It leaves out descriptions. Refresh it with
  `INSTA_UPDATE=always cargo test -p kix-cli cli_surface`.
- The tests that run `kix` against this repository build one cluster,
  `cli-fixture` (`clusters/test-cli-fixture.nix`), which defines its own
  packages. `.github/workflows/cli-tests.yml` therefore skips a pull
  request that changes only a package folder or another cluster. A new
  test builds `cli-fixture` too. A test that needs a real package belongs
  in `kix/lib/tests/` or in a test cluster that Change kind builds.
- `scripts/change-kind.py`, run by `.github/workflows/change-kind.yml`,
  builds the clusters in its `CLUSTERS` list with the head's `kix` at a
  pull request's base, and at `--head-build`: a head checkout whose
  `clusters/` comes from the base. It compares that snapshot and
  `kix-cli/schema/*.json`. It checks the pull request's change records
  against what changed (`CLAUDE.md`, Versioning and breaking changes).
- `kix/src/cluster/state_fixtures.rs` (`cargo test -p kix-lib cluster_state`)
  reads the cluster state kept in
  `kix/tests/fixtures/cluster-state/<version>/`, with today's readers:
  `activation::Record::of`, `current_record`, `Tenancy`,
  `drift::check_object`, and `lifecycle_of`. It compares the result with
  that folder's `expected.json`, and writes the file when it is missing. A
  release adds a folder only when it changes cluster state, and the test
  prints the folders that are safe to delete.

### Releases

Kix uses semantic versioning. Each change is a change record under
`changes/` (`changes/README.md`), and `scripts/change-records.py` checks
them. A release moves its records to `changes/<version>/` and writes its
`CHANGELOG.md` section from them. The `release` skill
(`.claude/skills/release/SKILL.md`) cuts one. `CLAUDE.md` § Versioning and breaking changes says what counts as
breaking.

The workspace version in `cli/Cargo.toml` decides when Kix is released. On
each push to main, the `version` job in `.github/workflows/cli-tests.yml`
looks for a `v<version>` tag in this repository. With none yet, the push is
a release, and merging a version change is what makes one. Three jobs then
start at once:

1. The `test` job runs the test suite. It runs on every change, not only
   releases. `cargo audit` on `cli/Cargo.lock` runs in
   `.github/workflows/security-audit.yml`: on a pull request that changes
   the lockfile, and once a day on main, where a failure opens an issue.
2. The `runtime` matrix job builds `.#kix-runtime-spec` for `x86_64-linux`,
   `aarch64-linux`, and `aarch64-darwin`, and runs
   `cli/runtime/assemble.py`. The `aarch64-darwin` entry also builds the
   macOS `kix` binary natively on the `kix-macos-nix` runner.
3. The `build` job builds the `x86_64-linux` and `aarch64-linux` `kix`
   binaries with `cargo zigbuild` targeting `musl`.

Every binary is built through `cargo auditable`, so it carries its crate
list. None of these jobs needs another, so the macOS runner builds while the
tests run. Then:

4. The `release` job waits for all three and packages each self-contained
   release archive (`kix-<system>.tar.gz`, unpacking to
   `kix-<version>-<system>/`) containing `bin/kix` and `libexec/kix/`
   (a folder for each program, such as `nix-2.35.4`, with `manifest.json`
   and `THIRD_PARTY_LICENSES`), alongside
   `kix-<version>-third-party-sources.tar.zst` for LGPL compliance, and
   `kix-<version>-changes.json`, the release's change records as JSON
   (`scripts/change-records.py json`). For each
   binary it writes the RustSec report that `cargo audit bin` reads from the
   binary's embedded crate list, ships it in the archive as
   `share/kix/cargo-audit.json` and beside it as
   `kix-<version>-<system>-cargo-audit.json`, and stops when a binary has no
   crate list or a known vulnerability. Because `release` waits for `test`,
   a failing test still stops the release.
5. The `without-nix` matrix job unpacks each archive on a runner with `/nix`
   unreachable and runs `cli/runtime/without-nix.sh` (`kix doctor`,
   `kix build minimal`, and `kix build helm`). In parallel, the `nix-builder`
   matrix job runs `cli/runtime/nix-builder.sh` on a runner with Nix installed
   as an untrusted user, checking that `kix build helm` produces identical YAML
   under both builders, that an untracked `kix.toml` is refused with the
   `git add kix.toml` hint, and that `nix build .#cluster-helm-activation` works
   on a `builder = "nix"` project.
6. Once `without-nix` and `nix-builder` pass, `publish` signs `SHA256SUMS`
   with the release key in the secret `KIX_RELEASE_SIGNING_KEY` (the "Sign
   checksums" step, which also checks the public key against
   `cli/kix/release-keys/`), writing `SHA256SUMS.sig`. While `cli/kix/release-keys/`
   holds no `*.pub` key, the step warns and the release goes out unsigned,
   which kix.run does not list, so Kix cannot install it automatically. Once
   a key is committed, an empty secret fails the step. It uploads the three
   platform archives, the third-party sources archive, the three audit
   reports, the change records, `SHA256SUMS`, and `SHA256SUMS.sig` to a copy
   of the release in [kix-run/kix-releases](https://github.com/kix-run/kix-releases),
   then publishes the release `v<version>` in this repository with the same
   files, which creates the tag `v<version>` on the release commit. Both
   releases have that version's `CHANGELOG.md` section as the notes and are
   marked `latest`. A prerelease is marked as one and never `latest`. The
   copy exists because the install command in the 0.7 docs downloads the
   latest release of kix-run/kix-releases, and stops after 2027-06-06
   (`ROADMAP.md`). The job then starts the site deploy, which builds kix.run/docs from the new tag and
   writes the release index (`.github/workflows/pages.yml`). Other pushes to
   main build no binaries.

A version with a `-` suffix, such as `0.8.0-rc.1`, is a prerelease. It is
released the same way, and its notes are written from the unreleased
change records (`scripts/change-records.py changelog`), which the release it
leads to takes. kix.run
lists it with `"prerelease": true` and never as `latest`, the docs site
builds no docs for its tag, and Kix installs it only when a command names
it in full (`policy::satisfies`) or a project's `flake.lock` pins its tag.
A minor such as `kix self install 0.8` never matches one.

#### Nightly builds

`.github/workflows/nightly.yml` publishes a nightly build of main every day.
`.github/workflows/bump-chain.yml` starts it once the day's package updates
have merged. A run at a fixed time, 09:00 UTC, publishes one on a day when
that did not happen yet, and someone can start one by hand
(`gh workflow run nightly.yml`). `scripts/nightly.py decide` publishes
nothing, and says why in the log, when main has not changed since the last
nightly, the last nightly is still being built, `changes/` holds no
unreleased records, or a release is being published. It does not wait for
main's checks, and records due for removal hold back only the release.

A nightly is a prerelease named `X.Y.Z-nightly.YYYYMMDDHHMM`, where `X.Y.Z`
is the next release by `change-records.py bump` and the stamp is the UTC time
of the run. While a release candidate is the workspace version, the name is
`X.Y.Z-rc.N.nightly.YYYYMMDDHHMM`, so it sorts after that candidate.
`scripts/nightly.py set-version` writes the version into `cli/Cargo.toml`
and the lockfiles in a commit on top of main, which the workflow force-pushes
to the branch `nightly`. Main gets no commit. The library reports the version
in `cli/Cargo.toml`, so the tagged commit must hold it.

The workflow then starts `cli-tests.yml` on that branch with the `nightly`
input. The `version` job writes notes from the unreleased change records, and
the usual jobs build and sign. A nightly skips `test`, `without-nix`, and
`nix-builder`, and a known vulnerability in its crates goes into its audit
report without stopping it, so a failing check never holds back a build. `publish` uploads the release to
[kix-run/kix-nightly](https://github.com/kix-run/kix-nightly), with a token
from the `kix-run-bump` GitHub App, where the newest nightly is the latest release, and then
pushes the tag `v<version>` to this repository. The release list of this
repository never shows a nightly. The site Worker sends downloads of a nightly
version to kix-run/kix-nightly, and the "Fetch release sums" step of `pages.yml`
fetches its sums from there, so the index lists it as a prerelease. A nightly
needs no change record moved, no `CHANGELOG.md` section, no cluster-state
fixture, and no entry in `REQUIRED_STOPS`. `stops.rs` treats a prerelease of a
required stop as older than the stop, so a cluster deployed with a nightly
still has to be deployed with the release.

The `prune` job deletes nightlies in kix-run/kix-nightly older than 90 days
(`KEEP_DAYS`), and the next index leaves them out. Their tags stay here, since
the "Protect release tags" ruleset forbids deleting a `v*` tag. A project
pinned to a deleted nightly still evaluates, but Kix can no longer download
that version. A machine that installed it still runs it.

A rehearsal with a nightly version
(`gh workflow run cli-tests.yml --ref main -f rehearse=0.0.1-nightly.202612190317`)
uploads its draft to kix-run/kix-nightly, which checks the app's access.
`gh workflow run nightly.yml -f dry-run=true` decides and publishes nothing.

A workspace version lower than the latest `v*` tag that is not a nightly
(compared as semver, so `0.8.0-rc.1` is below `0.8.0`), a release with no `CHANGELOG.md` section,
or a prerelease with no unreleased change records fails the `version` job,
before anything is built.
Running a failed release again is safe: the job skips a release that
already exists, deletes a draft that a failed upload left behind, and
creates the tag last, by publishing the release in this repository. A manual run
(`gh workflow run cli-tests.yml --ref <branch>`) builds the binaries as a
workflow artifact, reporting `<version>+<run number>`, and publishes
nothing.

A manual run with the `rehearse` input
(`gh workflow run cli-tests.yml --ref <branch> -f rehearse=0.0.1`, or a
prerelease such as `0.0.1-rc.1`) builds the archives as that version, and the `rehearse-release` job signs them with the
real key through `scripts/sign-release.sh`, the script `publish` runs. It
builds a copy of the release site with `web/scripts/release-index.mjs`,
installs from it with the install script and with `kix self install`, and
checks that both refuse a changed signature. It publishes nothing. To check
the site's Worker and release files, run `pages.yml` from the branch
(`gh workflow run pages.yml --ref <branch>`), which deploys a preview at
`<branch>.kix-run.pages.dev` instead of kix.run.

A pull request that makes a release (its version has no tag yet) runs the
same steps, except `publish`. Another pull request that changes the runtime,
cluster evaluation (`cli/kix-core/src/eval/`), or the Nix side of Helm renders
runs only the `runtime` job, which checks that each platform's runtime builds
and its programs run. The `build` binaries take about ten minutes to
build, so such a pull request runs `without-nix` and `nix-builder` only
through a manual run.

Linux jobs run on standard GitHub-hosted runners: `ubuntu-latest` for
x86_64 Linux and `ubuntu-24.04-arm` for arm64 Linux. Neither image has Nix.
A Linux job that needs Nix installs it with `.github/actions/setup-nix`,
which can also restore the Nix store from the GitHub Actions cache. Only runs
on main save to that cache. GitHub's hosted macOS runners are not free, so
arm64 macOS jobs run on the Mac Studio's self-hosted runners, which give each
job a fresh macOS VM. `kix-macos-nix` has Nix in its image, and
`kix-macos-nonix` has none. `without-nix` installs no Nix. `nix-builder`
removes the runner user from the daemon's trusted users before it builds.

The version reaches the build as `KIX_VERSION`. `kix::version::running()`
parses it at compile time and falls back to the crate version, and
everything that reports a Kix version (`kix --version`, a plan's
`kix.version`, compliance receipts) uses it.

#### What kix.run serves for releases

An installed Kix and the install script fetch only from kix.run, so moving
the archives to another host changes no shipped binary
(`discussions/163_cli_install_versions_and_upgrades.md` § 2):

| URL | Source |
| --- | --- |
| `kix.run/install` | `web/public/install`, with `Content-Type: text/plain` from `web/public/_headers` |
| `kix.run/releases/index.json` | written by `web/scripts/release-index.mjs` in the "Stage combined artifact" step of `pages.yml`, from the release tags and `web/releases/withdrawn.json` |
| `kix.run/releases/index.json.sig` | signed by `scripts/sign-index.sh` in the "Sign the release index" step of `pages.yml`, with the index key (`cli/kix/index-keys/`) |
| `kix.run/releases/v<version>/SHA256SUMS` and `SHA256SUMS.sig` | copied there by the same script |
| `kix.run/download/<version>/<file>` | a 302 redirect from the site Worker (`web/public/_worker.js`, `DOWNLOAD_ORIGIN`) to the release in `kix-run/kix` |

The "Fetch release sums" step of `pages.yml` downloads `SHA256SUMS` and
`SHA256SUMS.sig` for every `v*` tag from the releases of kix-run/kix. A tag with
neither file, such as a release published before signing or one tagged and
not yet published, is left out of the index. The index has this shape, and
readers skip fields they do not know:

```json
{
  "schema": "kix.run/releases/v1",
  "generated": "2026-11-08T12:00:00Z",
  "expires": "2026-11-15T12:00:00Z",
  "latest": "0.8.4",
  "releases": [
    {
      "version": "0.8.4",
      "date": "2026-11-07",
      "systems": ["aarch64-darwin", "aarch64-linux", "x86_64-linux"],
      "sums": "/releases/v0.8.4/SHA256SUMS",
      "signature": "/releases/v0.8.4/SHA256SUMS.sig",
      "download": "/download/0.8.4/"
    }
  ],
  "withdrawn": [
    { "version": "0.8.3", "reason": "it deletes Secrets on rollback", "use": "0.8.4" }
  ]
}
```

`latest` is `null` and `releases` is empty while no release is signed.
A withdrawn release is under `withdrawn` only. Kix (`release/trust.rs`)
accepts an index whose signature verifies against an index key, that has not
passed `expires`, and that is not older than the newest index Kix accepted
before, which it keeps in `<data dir>/release-index.json`. `pages.yml` runs
daily, because an index expires a week after `generated`. Deploy and rollback
read the kept index to refuse a withdrawn Kix (`KIX_ALLOW_WITHDRAWN` lets one
through and annotates the record `kix.run/withdrawn-kix`), fetching a new one
when it is more than a day old. Other commands only warn
(`kix-cli/src/commands/deploy/withdrawn.rs`). The release skill withdraws a
release.
`latest` is never a prerelease, so it is also `null` while only prereleases
are signed.
`node --test 'web/scripts/*.test.mjs'` tests the generator, the Worker, and
that `RELEASE_KEYS` and `INDEX_KEYS` in the install script match
`cli/kix/release-keys/` and `cli/kix/index-keys/`.
`sh web/scripts/test-install.sh` runs the install script against signed fake
releases on disk. `pages.yml` runs both, and shellcheck, before it deploys.

## Versions, selection, and installs

`discussions/163_cli_install_versions_and_upgrades.md` is the design of
installs and the hand-over, and `discussions/169_version_from_flake_lock.md`
of where a project names its Kix: the release tag of its `kix` input in
`flake.lock`. Every Kix can run, or install and run, the version a lock
pins.

- **Version** (`kix-core/src/version/mod.rs`): `Version` parses
  `<major>.<minor>.<patch>`, with an optional `-pre` and `+build`, and orders
  versions ignoring the build. `running()` is this Kix, parsed once.
  Messages that name a release use `release()`, which drops the build
  metadata. The plan document, receipts, the SBOM, and the audit keep the
  full string.
- **Project version** (`kix-core/src/flake_lock.rs`): `project_kix(dir,
  overrides)` reads `flake.lock` as JSON, with no Nix and no network, and
  returns `ProjectKix::Release(version)` when the root's direct input `kix`
  has a `v<version>` tag in its `original` (`ref`, with or without
  `refs/tags/`), or `ProjectKix::Development` for a `path` input, a local
  `git+file` repository with no ref, a ref that is not a release tag (a
  branch), an `--override-input kix`, or `library = "self"` in `kix.toml`
  (`project::library_setting`, set in this repository's root `kix.toml`,
  since its own flake provides the library). For a release it also reads
  `flake.nix`: when the url of the `kix` input now names another release tag
  (`pin_library::declared_tag`, which finds the url as pinning does), it
  returns `TagMoved`, `flake.nix asks for Kix Y, but flake.lock pins Kix X.
  Run \`kix upgrade --to Y\`.`, before Nix evaluates and rewrites the lock.
  Otherwise it
  returns a `LockError` whose message names one fix: `Missing` (no lock),
  `Input(InputError)` for a lock without the input `kix`, and `NoVersion`
  (no ref, or a commit). `input(lock, name)` finds the root's direct input
  `name` and returns its `original`, or an `InputError`: `Missing`,
  `Follows` (the input follows another flake), or `Malformed`, which
  `project_kix` turns into `Unreadable` with the lock's path. `pin_library`
  uses the same function, and `bare_ref` is the one place that strips
  `refs/tags/` and `refs/heads/`. A lock that names no version cannot say which version the
  project is on, so `NoVersion` asks for `kix upgrade --to <version>` with
  the version in use, then `kix upgrade`, since pinning a project that has
  no version builds nothing to compare. A project on a release hands over to
  that release, which reads `kix.toml` itself. Selection, the
  library check, `kix upgrade`, and `kix doctor` all read the version here.
- **Policy** (`kix-core/src/version/policy.rs`): the only code that compares Kix
  with a library. `LibraryVersion` is what Kix knows about a library's
  version (`Known`, `Older` for a library that publishes none, or
  `Unknown`). `library_next_step(kix, library)` says which side moves when
  the library needs a Helm that Kix does not ship
  (`eval::helm::HelmMismatch`). `Requirement` is `Minor` (`"0.8"`) or `Exact` (`"0.8.3"` or
  `"0.9.0-rc.1"`), and names a release for `kix self install` and
  `kix upgrade --to`, never a project. `satisfies` never matches a
  prerelease to a `Minor`. `check_library(kix, pinned, library)` is the one
  check between Kix and a project's library: the library a project evaluated
  must be the running Kix. `LibraryMismatch` says
  `flake.lock pins Kix X, but flake.nix now asks for Y. Run \`kix upgrade --to Y\`.`
  when `flake.nix` moved the tag in a way `declared_tag` cannot see (an
  attribute-set input, another repository, or a second url of the same
  repository still on the old tag), and names
  `KIX_SELECTED_BY` when the running Kix is not the one the lock pins.
- **Library check** (`check_library` in `kix-core/src/eval/nix.rs`): once per project in a run,
  it reads the project's version from `flake.lock` (before Nix evaluates,
  since evaluation writes a new lock when `flake.nix` changed), then one
  `nix eval --apply` of `legacyPackages.<system>` reads
  `kixConfig.builder`, `kixLibrary.version`, and `kixLibrary.projectRoot`
  (`library_facts`). This is the one evaluation that reads the library's
  version: `eval::nix::library_version` serves `pin_library` from it. The builder goes to `project::check_agreement`. For a
  project on a release, the version goes to `policy::check_library`, and a
  mismatch is `KixEvalError::LibraryMismatch`. A development library is
  never compared. It returns the library's
  `LibraryVersion`, which `eval_activation_index` passes to
  `eval_with_helm` for `HelmMismatch`, so no second evaluation reads it.
  Reading a bundle compares no versions: its header names no library
  version, so a bundle an older Kix library built plans and deploys while its
  format is one this Kix reads (`kix-bundle`'s
  `a_bundle_an_older_kix_library_built_still_plans` pins this).
- **Installs** (`kix/src/installs.rs`): `data_dir()` is `$XDG_DATA_HOME/kix`,
  or `~/.local/share/kix`, and `None` when neither variable is set. Then
  `installed()` is empty and an install fails with `installs::NO_HOME`. Each version is the unpacked release archive in
  `<data_dir>/<version>/` (`bin/kix` beside `libexec/kix/`). `installed()`
  lists the directories whose name is a version and that hold `bin/kix`,
  newest first, and skips `tmp-*` directories, which an install in progress
  uses. `running_install()` finds the running Kix among them.
  `<data_dir>/receipt.json` is written by the install script (`installer`,
  `version`, `installed_at`, and `link`, the path of the `kix` symlink).
  `kix self upgrade` moves the `link` it names, or `~/.local/bin/kix` when it
  names none, and writes the receipt back with the same `link`.
- **Selection** (`kix-cli/src/select.rs`): runs at the top of `main()`,
  before clap parses, because the Kix that should run may take other flags.
  It reads `--flake` (both `--flake X` and `--flake=X`) or `KIX_FLAKE`, and
  each `--override-input` pair (or `KIX_OVERRIDE_INPUT`), from the raw
  arguments. A remote flake reference, or a directory without `flake.nix`,
  is no local project and runs here. Otherwise it reads the project's
  version with `flake_lock::project_kix` and `decide`s: run here (the lock
  pins this version, or the project uses a development library), `exec` the
  installed version, install it and `exec` it, or stop with
  `This project uses Kix {X} (flake.lock), and Kix {X} is not installed. Automatic installs are off (KIX_AUTO_INSTALL={value}). Run \`kix self install {X}\`.`
  A `LockError` stops the command with its message. A development library
  prints one line,
  `note: this project uses a development Kix library ({what}), so Kix {version} runs it without checking its version.`
  `self`, `upgrade`, `completions`, `init`, `help`, and `--help` skip
  selection. Selection runs no Nix and makes no network request unless it
  installs. `kix --version` (`-V`) execs an installed match but never
  installs. Without one, it prints the version and a line on stderr that
  names the missing version, the development library, or the lock error.
- **Hand-over contract**, which every Kix version keeps: the chooser `exec`s
  `<install>/bin/kix` with its own arguments unchanged and the environment
  variable `KIX_SELECTED_BY=<path of the chooser>`. A Kix that finds the
  variable set never selects again, which ends any loop, and still runs the
  library check. `plugin.rs` clears it before it runs a plugin. The first
  line of `kix --version` is always `kix <version>`, which the release job
  checks. When `KIX_SELECTED_BY` is set, a second line on stderr reads
  `  started from {chooser}`, and another names the `kix` on `PATH` when it
  is a different version.
- **Release client** (`kix/src/release/`): `Source` is `https://kix.run`, or
  a directory laid out the same way in tests. `index` reads
  `releases/index.json`. `verify` parses `SHA256SUMS.sig` and checks it with
  `ring`'s Ed25519 against the keys compiled into Kix (`KEYS`, from
  `cli/kix/release-keys/`). `install` picks the newest release that satisfies the
  requirement for this system, says
  `Installing Kix {version} (this project uses {X})` when selection
  installs, verifies the
  signature, downloads the archive through `kix.run/download/`, checks its
  SHA-256, unpacks it into `tmp-<version>-<pid>`, and renames that to
  `<version>` only after every check passed. When the rename fails because
  another process installed the same version first, the install counts as
  done. The index, `SHA256SUMS`, and the signature are capped at 1 MB, and
  an archive at 500 MB. `latest` returns the newest release that lists this
  system. It refuses archive entries with
  an absolute path, `..`, or a link that leaves the archive's top directory.
- **Change records of a release**: `release::changes` fetches
  `kix-<version>-changes.json` from the release's `download` path, after
  checking `SHA256SUMS` against its signature (`verified_sums`, shared with
  `install`), and checks the file's SHA-256. `Ok(None)` means `SHA256SUMS`
  lists no such file, which is true of every release made before change
  records. `fetch_index` reads the index, whose releases carry `date`.
- **Install records**: an install keeps the release's `SHA256SUMS`, its
  signature, and the archive in `<version>/.kix-release/`
  (`release::record`, and the install script). `record::check` verifies the
  signature with the built-in keys, the archive against the sums, the
  archive's top directory against the version, and every installed file
  against the archive. `release::install` runs it when the version is
  installed already, which `kix self install` and `kix self upgrade` reach,
  and refuses a version that differs unless `reinstall` is set. Selection
  and `kix upgrade` run installed versions without the check.
- **`kix self`** (`kix-cli/src/commands/self_cmd.rs`): `install <version>`
  (`--reinstall`), `verify [<version>...]`, `list`, `prune` (keeps the
  newest two, the running one, and the first `kix` on `PATH`), and `update` (installs the newest release for this
  system and moves the receipt's `link` when the receipt says the install
  script installed the running Kix, and exits 1 otherwise).

| Variable | Read by | Meaning |
| --- | --- | --- |
| `KIX_SELECTED_BY` | selection, `--version`, `doctor` | Set by the Kix that chose this one, to its own path. Suppresses selection. |
| `KIX_AUTO_INSTALL` | selection | `0`, `false`, or `no` stops Kix from downloading a version. Selection then stops with the `kix self install` hint. |
| `KIX_DATA_DIR` | `installs::data_dir` | Tests only, and not documented for users: replaces the data directory. |
| `KIX_RELEASE_SOURCE` | `release::Source` | A site laid out like kix.run, such as a mirror, in place of `https://kix.run` (documented for users). An absolute path is a directory with that layout, which only tests use. |
| `KIX_RELEASE_TEST_KEY` | `release::verify` | Tests only: a hex Ed25519 public key trusted beside `KEYS`, honoured only with a directory `KIX_RELEASE_SOURCE`. Only a build with the `kix` crate's `test-release-key` feature reads it, which `kix-cli`'s dev-dependencies enable, so the release binaries ignore it. |

The install script reads `KIX_VERSION`, `KIX_INSTALL_DIR`, and
`XDG_DATA_HOME`, and, in its test only, `KIX_INSTALL_SOURCE` and
`KIX_INSTALL_TEST_PUBKEY` (honoured only with a `file://` source).

Kix downloads only Kix itself. The programs it runs arrive inside the signed
release archive, and Kix never downloads them separately.

Tests: `kix-cli/tests/select_test.rs` (selection, the hand-over, auto-install
from a directory source, and `kix self`, without Nix), the integration test in
`kix-cli/tests/pin_library_test.rs` for pinning the library and the check
of a tag that moved after the lock (needs `KIX_RUNTIME_DIR`), and the unit
tests in `flake_lock.rs`, `version/`, `installs.rs`, and `release/`.

## Change records

`changes/README.md` describes the records: one Markdown file per
user-visible change, with a TOML header. `scripts/change-records.py json`
writes a release's records as `kix-<version>-changes.json`, which the
release publishes. `kix-core/src/changes/` holds the serde types `kix
upgrade` reads that file with (`Document`, `Record`, `Kind`, and the schema
check). `kind`, `touchesData`, and `requiredStop` have no default, so a key
the script renames fails to read. `olderCannotRead` defaults to false,
because releases before it existed leave it out. `kix-core/tests/changes_json.rs` reads a
fixture the script wrote, so the two stay in step.

A refusal for a removed or renamed option starts with the record's id in
brackets, and the id comes from `scripts/change-records.py next-id`. People
search CHANGELOG.md for the id, and tools match it.

### Several versions of Kix in one project

`discussions/archive/174a_kix_versions_in_one_flake.md` is the design. A project
may hold clusters on different versions of Kix. Each version is an input of
`flake.nix`: `kix`, the project's default, and one more for each other version,
such as `kix-stable` or `kix-next`. An input may pin an older or a newer
version than `kix`. The `[versions]` table of `kix.toml` lists the clusters
under each input. `flake.lock` still holds every version.

- **The table** (`kix-core/src/versions.rs`): `Versions::read` reads it as
  leniently as `library_setting` reads `library`. `Versions::check` refuses a
  key that is no input of the lock (`NoInput`, or `NotLocked` when
  `flake.nix` already names it). `Versions::parse` refuses a cluster listed twice and
  a cluster with the name of an input. `choose(dir, cluster)` runs once per
  command, from `dispatch::prepare_evaluation`, and stores the cluster's
  input and the flake reference of what the lock pins for it (`locked_ref`).
  A cluster the table leaves out is `Unlisted`.
- **Swap at evaluation**: the outputs of `flake.nix` read only the input
  `kix`. `GlobalArgs::input_overrides` adds `--override-input kix <locked
  ref>` for a cluster on another input, so every evaluation of that command
  uses the cluster's library. No version of Kix evaluates another version's
  library. An `--override-input` of the cluster's own input replaces it
  there, and `dispatch::warn_unused_override` warns about an override of
  `kix` that does not apply. `kix/lib/mkFlake.nix` refuses a cluster built
  with another input's library, for plain `nix build`.
- **Finding the cluster before parsing** (`select.rs`): `scan` builds the
  clap definition (`cli::command()`) and reads from it which flags take a
  value, which words are commands, and which commands take a cluster: the
  ones whose first positional argument is named `cluster` (`CLUSTER_ARG`).
  It keeps no list of its own. `Command::cluster_name` says the same after
  parsing, with no catch-all arm, and the test
  `a_command_has_a_cluster_exactly_when_its_first_positional_is_named_cluster`
  (`cli.rs`) checks that the two agree for every command. A command that
  names no cluster runs in the Kix of the input `kix`.
- **Settings a version does not know**: every version refuses them
  (`ProjectConfig::parse`, and `unknownArguments` in `mkFlake.nix`), as in a
  project with one version. No release may require a setting that the
  previous minor release refuses (`.claude/rules/versioning.md`).
- **Where it shows**: `kix list clusters` adds `KIX` and `INPUT` columns to
  its text form (JSON stays the list of names), `kix doctor` prints a line
  for each input (`check_versions`), and the deploy receipt records
  `builder.kixInput`.
- `kix status` and `kix snapshot` take a cluster's key in `flake.nix`, as
  `kix rollback` does: `CommandContext::cluster_identity` (and
  `cluster_identity_after` for `kix status`, which sets up the project only
  when it must evaluate).

### `kix upgrade`

`kix upgrade` takes an optional name (`upgrade/subject.rs`, `Subject`). With
no name, or the name of an input, it moves that input to a newer release and
builds only the clusters `[versions]` lists under it. An input other than
`kix` moves to the release `kix` pins unless `--to` names one, and `version_of_kix`
refuses to take it back when it already pins a newer one. An input `flake.lock` does not hold yet keeps the tag `flake.nix`
names (`pin::first_lock`). An input with no clusters is only pinned. With the name of a
cluster, `--to` names an input, and `upgrade/relocate.rs` moves the cluster
there: it builds the cluster on the version it is on, lists it under the new
input (`versions::move_cluster`, which edits the text of `kix.toml` and reads
it back), builds it again, and reports like any upgrade. `kix-upgrade.json`
records `input`, `cluster`, and `clusters`, so a stopped run resumes only
under the same name, and `check_deploy` holds back only the clusters the
upgrade built.

`kix-cli/src/commands/upgrade/` moves a project to a newer Kix. It skips
selection, and the Kix that runs it evaluates nothing: every list and build
is a subprocess of the installed Kix of the version being tried (`run_kix`,
with `KIX_SELECTED_BY` set, per the hand-over contract). From another
version it reads only `-o json list clusters` and the directory `export <c>
--out <dir> --with-kix-metadata` writes. Versions before 0.10.0-rc.4 take
the older spelling `export --for audit`, which `new_command_line` picks.
The packages in use come from those exports: `compare::package_ids` reads
`spec.package` of each PackageInstance (null for a project's own package,
an inline package, or an import). `phases::packages_in_use` takes the
union over complete builds, and is unknown when a build cannot be read or
names no package (Kix 0.10.0-rc.4 and older record none; a project that
installs no Kix package looks the same and counts every record). The set
is known only once both ends built every cluster: `begin` writes every
data record into `dataChanges` and no `packageIdsInUse`, and `finish`
reads `before/` and the goal's build, then writes both. A failed step
built only some clusters, so `stopped_at` marks notes from `before/`
alone and changes no decision.

- `target.rs` (pure): `decide` is the one place that chooses the target.
  It reads the pin, the stopped run being resumed (its baseline `from` and
  `requested`), and `--to`, and returns a `Decision` that `run` only acts
  on and prints: `Proceed`, `PinOnly`, `NothingToDo`, `RefuseOlder`,
  `ResumeNotNewer`, `NoRelease`, `InvalidTo`, `ResumeNeedsTo`, or
  `NeedsReleases`, which asks for a second call with the release index (so
  an exact `--to` at or below the pin needs no network). Whether a target
  is newer is `policy::judge_upgrade` in kix-core: never below the pin,
  and newer than the baseline. `flake_lock::moved_tag_next_step` asks the
  same function.
- `plan.rs` (pure): `usable` (releases for this system, no prereleases),
  `choose_target` (`--to`, and `[upgrade] min-age` from
  `ProjectConfig::upgrade_min_age`), `steps` (the newest patch of each
  minor after the project's, ending at the target; a prerelease `from`
  takes the newest release of its own minor first), `required_stop` (the
  earliest release in (from, target) with a `requiredStop` record ends the
  upgrade at the newest patch of its minor), and `applying` (which
  lists every record in range and sets `names_package_in_use` when an
  entry of the record's `packages` is one of the package ids in use; ids
  match exactly, such as `experimental/coredns`, and no record is left
  out), and `touches_project` (false only for a record whose sole subject
  is packages not in use; the ids in use come from the builds before and
  after, so a package that graduates within the range is in use under
  both its ids; `finish.rs` keeps only touching records in
  `dataChanges`, the review list, and the needs-person finding). When the baseline is a prerelease, `route.rs`
  fetches its records into `Route::shipped`, and `applying` leaves out a
  record of the same version that is identical to one it shipped. The
  route itself (`required_stop`) still reads every record.
- `compare.rs` (pure): `load_dir` reads an export, keeps the
  `kix.run/package` annotation, takes each manifest in the form a deploy
  compares (`hash::hashed_form`, which leaves out the tracking annotations
  and keeps ones such as `kix.run/readiness`), and drops
  Activation and PackageInstance; `package_ids` reads the package ids of
  an export's PackageInstance objects; `compare` gives added, removed, and
  changed objects, each `sensitive` (RBAC, Secret, NetworkPolicy, Cilium policies,
  Certificate, or an Ingress or Gateway whose TLS changed).
- `pin.rs`: `prepare` returns the `kix::pin_library::Plan` for a step, and
  `pin` applies it. A failed lock (`PinError::Lock`, exit 2) or a library
  that is not the target (`PinError::ByHand`, exit 3) puts `flake.nix` and
  `flake.lock` back as they were at the start of the step.
- `out.rs`: the text a run prints, from the approved output design: the
  `Upgrading Kix <from> -> <to>` line, one line per phase (`Building 6
  clusters with current Kix 0.10.0 (prod, ...)... ok`, `Installing Kix
  0.12.1... ok`, `Pinned project to Kix 0.12.1 (updated flake.nix, flake.lock)`), the
  release notes grouped as `Cluster state unreadable by older Kix`
  (records with `olderCannotRead`, whatever their kind),
  `Config changes required`, `Command changes` (error records that change
  only `kix` commands or flags, which `plan::can_fail_build` says cannot fail
  a build), `Behavior & data changes`, `Security fixes`, and `Notes`, the
  `Manifest changes` lines
  (`+`, `~`, `-`, `[review: <Kind>]`), and the
  numbered "review before deploying" list. `excerpt` keeps a failed
  build's output from its last `error:` line (miette's `│` gutter removed),
  or its last 15 lines, and the whole output goes to
  `<work dir>/logs/<version>/<cluster>.log`. Every stop ends with a `Next:`
  line, refusals exit 1, and the user-facing text never says "change
  record". The preview's stepping plan and the removal of temporary
  versions print only with `-v`.
- `search.rs`: `git ls-files` and a line search of the scripts and CI files
  (`script_by_name`, plus extensionless files with a shell `#!` line) for
  each `cli` entry of the applying records. `needle(entry, kind, cli)` is
  the one reader of a `cli` entry: `out.rs` prints "Check scripts and CI
  for ..." only for entries it accepts. It turns an entry into a `kix`
  command path and flags, each with its required value (the word after the
  flag; a capitalised placeholder such as `FILE` means any value). Each
  flag's other spellings come from the running Kix's clap tree, or the
  flag matches literally when the tree lacks it. A match needs a `kix`
  word, then the path words in order and every flag, before the next
  `kix`, `&&`, `||`, `|`, or `;` (shell continuations joined). An entry
  with no flag is a needle only for an `error` or `silent` record. An entry
  that starts with neither `kix` nor `-` matches as a whole word.
- `report.rs`: `UpgradeReport`, what `-o json` and `-o yaml` print
  (`schema/upgrade.schema.json`). `run` makes one, the phases fill it, and
  `run` prints it however the run ends. The `tell!` macro sends every line
  for a person to stderr then.
- `state.rs`: `kix-upgrade.json` (`kix.run/upgrade/v1`). The run writes it
  before the first pin (`fix-needed`, the step `started`) and after each
  step, so a project left part of the way always has one. A state that is
  `fix-needed` or `edit-needed` resumes: `from`, `before`, the steps, the
  acknowledgements, and `requested` (the first run's
  `--to`, or `latest`, used when the resume passes none) come from the
  file, and the target and any required stop are worked out again. The
  packages in use are read when the upgrade finishes, from the cached
  `before/` build and the goal's new build, never from
  `packageIdsInUse`. A
  state that Kix 0.10.0-rc.4 or older wrote has no `requested`, and its
  resume without `--to` is `ResumeNeedsTo`. A resume refuses a
  target below the version the project is pinned to now. A resume never runs the
  version the upgrade started from, and refuses when `before` is gone.
  Another run refuses while the last state has unacknowledged
  `dataChanges`. `Unacknowledged::of` decides which `dataChanges` hold back a
  deploy of a cluster: references not in `acknowledged`, for a cluster the
  upgrade built. `check_deploy` (called from `main` for every deploy but a
  dry run, before the runtime check) refuses on them, and `kix plan` prints
  `plan_text` or `plan_markdown` and exits 3; `--acknowledge` adds to
  `acknowledged`.
- `halt.rs`: `Halt`, how a run ends early. Every phase returns
  `Flow<T>` (`Result<T, Halt>`): `Refused(text)` prints the text and exits
  1, `Stopped(exit)` exits with a code after the phase printed why, and
  `Error` goes to `main`. `run` is the one place that turns a halt into the
  command's `Exit` (`Halt::end`).
- `mod.rs`: the run. `upgrade` calls one function per job, each in its own
  file. `choose.rs`: `choose` (the target decision, fetching the index only
  when it is needed) and `conclude` (every decision that does not proceed).
  `route.rs`: `plan_route` (records, required stop, steps). `preview.rs`:
  `dry_run`. Then on `Run` (`run.rs`, which also pins and builds one step):
  `baseline` (build the project as it is, or reuse a stopped run's cache),
  `begin` (write the state), `walk` (pin and build; `walk_from` decides
  where a stopped run goes on), and `stopped_at` (a failed step;
  `stopped_lines`), all in `phases.rs`, and `finish` (compare, notes,
  review list; `finished_status` decides the final status) in `finish.rs`.
  `pins.rs` handles instance pins. `baseline` saves how they compare with
  their packages (`before-pins.json`, from `kix list image-options`), and
  `Run::step` calls `settle_pins` before it builds: it removes the pins of an
  instance when one of them was ahead before and none is now, and stops with
  exit 3 for an older pin without `holdBack`. A failed jump puts the pin files
  back before the smaller steps.
  `subprocess.rs` runs the other Kix (`run_kix`, `clusters`,
  `new_command_line`), and `acknowledge.rs` holds `--acknowledge`,
  `check_deploy`, and `Unacknowledged`. The builds live under
  `default_cache_dir()/upgrade/<sha256 of the project path, 16 hex>/`
  (`before/`, and one directory per version). `Run::step` plans the
  library move, and stops for a `flake.nix` edit, before it installs the
  version, then pins and builds. The version the project is on comes from
  `flake.lock` (`project_version`, through `flake_lock::project_kix`).
  `--to` with that version prints `Already on Kix X. Nothing to upgrade.`
  before the release index is fetched. A project whose lock pins no version
  (no lock, no tag, a commit, a branch, or a folder) has nothing to build
  and compare against, so `pin_only` pins the target (an exact `--to`
  without the index, else the chosen release) and builds nothing; a project
  with `library = "self"` is refused. When a person moved the tag in
  `flake.nix` by hand (`TagMoved`), `project_version` sets it back to the
  lock's tag (`pin_library::reset_moved_tag`) and the upgrade runs from the
  lock's version. A dry run changes nothing, runs no Kix, and builds
  nothing, so it does not know the packages in use and marks no note.
  A dry run's `Next:` line
  repeats `--to` as typed. An exact prerelease in `--to` is a target, found in the full
  index, and its own change records count.
  Exit 2 on a failed build or lock, 3 when a person should read the result
  or edit `flake.nix`, and the versions this run downloaded, other than
  `from` and the pinned one, are removed.

Tests: `kix-cli/tests/upgrade_test.rs` publishes fake releases (shell
scripts that list and export from files in the project) with signed change
records on a directory source, and the unit tests in each module.
Its projects take the Kix library from a local Git repository with a tag
per version, so pinning runs the Nix of the Kix runtime.
`kix-cli/tests/pin_library_test.rs` pins a branch and a commit to a tag
against such a repository.

## Deploy pipeline

```
new Build (Build::of_flake, or --bundle → Build::carried; checked for a retired domain, then stamped) → Build::installable refuses a stale pin
  → kix::plan::Planner::run(build, OldSide) (kix/src/plan/planner.rs), which prints nothing and reports through PlanEvent:
    → the command's session (`OldSide::Cluster(LazySession)`, see "Sessions") names the context and API server from its one kubeconfig read, reported as `PlanEvent::Connecting` before it contacts the API server, and the `Connection` is kept on `Connected` for the plan document's `kubernetes` field and the JSON deploy log's first `kubernetes` line
    → connect, then `TargetChecks::run`: `plan::check_target`, which the operator runs too, with the binding check (`cluster::binding::check`, see "Cluster binding"), the name check (`binding::check_name`), the Kubernetes version check, and the platform grant check (see "Platform grant check"). A build bound to another Kubernetes cluster, an unbound build where a bound one has deployed, or a key-named build over a cluster that Kix 0.6 deployed as `cluster` is refused before anything else is read
    → the baseline: Baseline::of_cluster (or --offline, OldSide::LocalCache: Baseline::of_cache); with no Active record and no `cluster.kubernetes.uid`, `PlanEvent::Unbound` carries the live `kube-system` UID for the note that says how to bind the definition
      (store path GC'd? → reconstruct old manifests from the live objects naming the Active, Failed, or kept-orphan records: SweepScope::Records { cluster, hashes })
      → the baseline's builds feed only the package diff people review: the Active build, the builds the Active record's status.orphansKeptFrom names (a record an older Kix wrote), and each Failed or Partial record's build when this machine has it
      → leave out the Failed records if another (non-operator) deploy of this cluster is Deploying
      → else every Failed or Partial record is folded in; one whose build is not here is resolved without it (the one planner takes it in), and `PlanEvent::FailedValuesUnknown` says the package diff cannot tell the values it wrote from drift
    → the changes (see "Baseline: what a plan compares against"):
      connected → the one planner. Its ledger comes from revisions (`decide::Ledger::of`), read after the conversion a run writes first when a record has no map (`revision::convert::plan`, after `inventory::list_managed`, and `Tenancy::with_conversion`). Then list the build's objects and the ones the ledger names (`listed_ids`), and `decide::decide` (one rule per object; orphans; the objects that need the migration write, see "Migration to revisions")
      --offline → Baseline::changes: detect_changes against the cached build, a preview only
    → Planner::plan: keep_shared, DeployPlan::from_graph_and_changes (no wave layer), the package diff
      → plan::objects::of: refuse unless every write and delete is one the package-grouped plan shows (see "Writes the plan shows")
  → when connected and there is something to write: the engine over the plan as a dry run (`kix plan`)
  → show package-grouped plan, refused writes, drift, and whether this deploy raises the Kix minor recorded on the cluster (`stops::raises`, the other side of the `stops::check` refusal; plan field `raises_kix`, set only when `CheckedPlan::writes` says the run writes to the deploy lock) → stop if a write would be refused (`--on-error stop`) → `deploy::decide` (`CheckedPlan::start`, which writes nothing): `Start::Nothing` exits before asking → confirm → `Start::Supersede` takes the lock and marks the folded-in failed records Superseded (`deploy::supersede`, `CheckedPlan::supersede_failed`), applying nothing
  → `--offline` only: connect, `TargetChecks::run`, then `Planner::recheck` plans again from the live cluster, refuses with `PlanError::OfflinePlanDiffers` when that plan writes or deletes other objects than the confirmed one (`plan::offline::compare`), and otherwise the run uses it
  → head::take (the deploy lock, bound to the generation the plan read; see "Deploy lock"). Before planning, and again in `kix-cli`'s `lock::take`, a command refuses when an operator older than this Kix drives a current, queued, or deploying record of the Kix cluster (`operator::refuse_older_operator`)
  → CheckedPlan::run → scheduler::run_deploy (DAG-streaming, SSA + readiness per node, every write through Lock::guarded; the objects labelled `RevertsDrift` applied with force; the migration write right before an object's first apply)
    → record.begin: give records an older Kix wrote revisions (`revision::convert::run`), then create the Activation CR and the run's revisions; mark it Deploying (an Active or Degraded record keeps its phase) and set `status.unfinishedSince`, which only `settle_phases` of a run without failures removes
    → `DeployPlan::checks_build` (`CheckedPlan::checks_build`, `LivePlan::run`): after the last write, check every unchanged node that nothing with a task depends on (`Run::start_last_checks`). Set unless the run writes and deletes nothing over a record that `Record::ended_well`, and never for `--only` or a drift repair. A failed one stops the run under either `--on-error` mode
    → a run with a failed node deletes no orphans (a drift repair still does)
  → the migration write to each unchanged object and kept orphan that needs it (`ResourceIo::migrate_unchanged`, best-effort) → release each orphan another Kix cluster still deploys (`ResourceIo::release`; a failed one stays in `left`) → DeployRecord::before_prune renews the lock → prune orphans (named in the plan and in `DeployEvent::PruneStart { resources, kept, delete }`, which carries the never-pruned orphans in `kept` apart from `resources` under every policy: Namespaces, CRDs, and objects whose package set `whenRemoved = "keep"` (`Prior::keep`), so each renderer lists them as kept; warn-only unless `--prune`; with `--prune-first`, `Ending::PruneFirst` runs this prune right after `begin`, before the first node, and passes the remaining orphans to `finalize`) → finalize activation
    (finalize: record_finish → Lock::commit → settle_phases; the caller releases the lock)
    (stopped before finalize? → record.abort marks the record Failed)
    (finalize failed? → DeployError::FinalizeFailed: exit non-zero, build not cached as current)
```

## Cluster identity

The `<cluster>` argument is a flake attribute (`clusters.harbor =
./test-harbor.nix` makes it `harbor`). A cluster is identified by its
`buildCluster` `name`, which `mkFlake` defaults to the attribute and a
definition may set itself (`test-harbor`); the build writes it into
`kix-packages.json` (`StoreGraph::cluster_name`) and the Activation record's
`kix.run/cluster` label. Every lookup of cluster state
uses that name: the Activation records, the `SweepScope::Cluster` sweep, and
the local cache files `~/.cache/kix/activations/<name>.{path,root,kept-*}`.
`kix deploy` takes the name from the build, and `kix list resources`
from the evaluated `ClusterOutput::cluster_name()` (the
build's record label; `ClusterOutput::name` is the attribute). Commands that
read state without building, or before building (rollback, gc, and
compliance attest
`--from-cluster`), call `CommandContext::cluster_identity(arg, Lookup)`.
Evaluating `kixClusters.<attr>.name` forces the definition's `buildCluster`
call, nearly a whole cluster evaluation that needs the flake's inputs, so it
is the last step: with no flake (`--flake` names a directory without
`flake.nix`) the argument is the name; when an Activation record in the
current context carries the argument as its `kix.run/cluster` label
(`activation::records_exist`, one LIST with no discovery) the argument is the
name; otherwise `kix::eval::eval_cluster_name()` evaluates it, and a flake
that does not define the attribute or has no `kixClusters` leaves the
argument. The flake reference goes into the installable
(`<flake>#.`, `eval::nix::read_outputs`), so `--flake github:...` works. When the evaluation fails, `Lookup::Mutating` (rollback
and gc) is an error naming the attribute and the failure;
`Lookup::ReadOnly` prints a warning and uses the argument. When gc builds the
current files (`gc::files_build`), it refuses a build whose `cluster_name`
differs from the name it resolved first.
`kix snapshot` and `kix status` need no flake and take the name
itself.

The cache file carries no kube context, so two contexts deploying clusters
of the same name share it. gc takes the build it keeps from the Active
record (`kix::plan::baseline::active_build_dir`, which uses the cache only when
`store::build_hash_of` matches the record's hash), and `kix deploy
--offline` refuses after connecting when the cached build is not
the context's Active build (`check_cached_baseline`).

## System resolution

Every flake lookup names the system Kix was built for
(`eval::nix::current_system`, chosen at compile time from the target
triple): `legacyPackages.<system>.kixClusters`,
`legacyPackages.<system>.kixPackages`, `kixClusters.<attr>.info`, and
`kixClusters.<attr>.activationIndex` (evaluated via `nix eval --raw` into
Kix's local store). There is no `--system` flag and no probing of other
systems; `kix.lib.mkFlake` emits all four systems by default, so a flake
usually has the one Kix asks for.

Every lookup goes through `eval::nix::read_outputs`: Nix evaluates the
whole flake (the installable `<flake>#.`) and an `--apply` function
(`outputs_fn`) selects the attribute. The function returns `{ value }` or
`{ missing }`, which names the system, the output, the cluster, or the field
(`eval::nix::Missing`). Kix never asks Nix to follow an attribute path. From
Nix 2.35, Nix reports a type error raised while it follows a path as an
attribute the flake "does not provide", which hid the real error. Inside
the function, the error is an ordinary evaluation error. When the current
system is absent and others exist, the lookup fails with
`KixEvalError::SystemNotProvided`, which names both and says how to add the
system to `mkFlake`'s `systems`. When the flake has no such output for any
system, `kix list` reports `NoKixOutputs`, the cluster lookups and the build
report `ClusterNotFound`, and `eval_cluster_name` returns `Ok(None)`. A
listed cluster without `activationIndex` is `KixEvalError::Internal`, a bug
in the library. Exit codes do not change.

## Cluster binding

A definition may set `cluster.kubernetes.uid`, the UID of the target
cluster's `kube-system` Namespace, which never changes for the life of a
Kubernetes cluster and differs for every one. The build carries it in
`kix-packages.json` as `kubernetes.uid` (`KixPackageIndex::kubernetes`,
`StoreGraph::kubernetes_uid`; absent in builds from before the field, which
read as unbound), the Nix-rendered Activation record carries it as the
`kix.run/kubernetes-uid` label (`keys::KUBERNETES_UID`), and `Records::submit`
writes the same label on an operator-driven record.

`cluster::binding::check(client, connection, action, cluster, declared)`
runs in every command that applies a build of the definition, after it
connects and before it reads or writes anything else: `Planner::run` under
`OldSide::Cluster` (deploy, plan, `--plan`, `--bundle`, `--operator`),
`deploy::run_deploy_async` and `deploy::run_operator` when the plan did not
connect (`--offline`, through `CheckedPlan::target_checks`),
`gc::run_soft` and `gc::run_hard_async` right after connecting, and the
operator's Queued branch (through `plan::check_target`,
which reads only the build's `kix-packages.json`). It has two halves. A
declared UID (`check_declared`) is compared with a GET of
`/api/v1/namespaces/kube-system`; a 403 is its own refusal naming the
permission to grant, worded for the account or for the operator's service
account. An undeclared one (`check_unbound`) lists the Activation records
with the label (`activation::bound_record`, one LIST with no discovery, 404
when the CRD is absent) and refuses if one of them finished a deploy
(`Active` or `Degraded`, or carrying `kix.run/deployed-at`), whichever Kix
cluster wrote it. A Failed or Queued record that never deployed does not
lock the cluster; it then reads the live UID too, so a label that is not this
cluster's (records restored from another cluster, `UnboundRestored`) is
named as such and the advice gives the live UID. `rollback::plan_rollback`
runs only `check_declared`, once the target build is loaded: the target is a
build this Kix cluster deployed here before, so a target from before the
definition was bound is not a wrong-context mistake. The messages
(`BindingError`, rendered by `BindingError::render`) open with what does not
match, then "Nothing was applied to the cluster." or, for `gc`
(`binding::Action::GarbageCollect`), "Nothing was deleted from the cluster.",
then `Why:` and `Next:` blocks. They name the context and server URL from the kubeconfig
(the session's `Connection`, read with the client from one kubeconfig read), or the operator's own API
server (`Connection::InCluster`); API refusals render through
`errors::api_error` as `HTTP <code> <reason>: <message>`. The operator marks
a refused Queued record Failed (`Records::fail_queued`) with the message and
publishes a Warning event (`K8sEventObserver::warn_now`); when the check could
not run (`BindingError::is_unread`), such as on a 403, it leaves the record Queued, publishes the event, and returns an error so the record
is retried. Read-only commands do not check; `kix status -v` prints the live
UID, and its JSON carries it as `kubernetes.uid` (`status::KubernetesId`).
The lock is lifted by removing the label from the records, which the how-to
page documents.

The same `Connection` names the target before anything is read. `kix plan`,
`kix deploy`, `kix rollback`, `kix gc`, and `kix migrate domain` print
`Connection::connecting` ("Connecting to context <name> (<server>)...")
once, before they connect. `kix plan --read-only` prints it on stderr
(`diff::Baseline::Live`). JSON output carries it as `binding::Target`
(`{context, server}`): the plan document's `kubernetes` field (`null` when the
plan did not connect), the JSON deploy log's first line (`type: kubernetes`),
`kix history`'s `kubernetes` field, and `server` beside `context` in `kix
status`. On the first deploy of an unbound definition the planner reports
`PlanEvent::Unbound`, which prints `binding::unbound_note`: the context, and
the `cluster.kubernetes.uid` line to add, with the live UID when the account
may read it.

`binding::check_name(client, connection, cluster, name_from_flake_key)` runs
beside the binding check (`plan::check_target`), in deploy and plan and in the
operator before it starts a Queued record. Kix 0.6
named a cluster `cluster` when its definition called `kix.buildCluster`
without `name`; `mkFlake` now names it after its `clusters` key and marks
that in `kix-packages.json` as `nameFromFlakeKey`
(`KixPackageIndex::name_from_flake_key`, `StoreGraph::name_from_flake_key`;
absent reads as `false`). When it is set, the check refuses
(`BindingError::RenamedByFlake`) if no deploy under the new name has finished
(`activation::ever_deployed`; the operator's own Queued record must not count)
and the cluster has Activation records for `cluster`
(`activation::records_exist`), with two LISTs and no discovery. Setting `name` in the definition turns it off.

## Deploy lock

`kix::cluster::head` owns the `ActivationHead` (`activationheads.kix.run`,
cluster-scoped, named after the Kix cluster, labelled `kix.run/cluster`, no
`managed-by` label so no sweep lists it): `status.current`,
`status.generation`, `status.lock` (`LockState`: `holder`, `hint`,
`activation`, `purpose`, `renewed`, `durationSeconds`, `waiting`), and
`status.writer` (`Writer`: `version`, `program`). Its CRD is defined in
`crd.rs`; it has no status subresource, and every write is a PUT of the
whole object with the `resourceVersion` the writer read.

`kix::cluster::own_crds` installs and updates Kix's four own CRDs
(Activation, PackageInstance, ActivationHead, PackageInstanceRevision).
`head::take` and the operator's start call `own_crds::ensure_all`, which reads
all four, then for each one acts on `decide(mine, live)`: create when absent,
replace `spec` by PUT with `resourceVersion` when the live number is lower,
leave it when equal or higher, and refuse (`CrdError::NotServed`) when a
higher one does not serve this program's version. It waits once for every
CRD it wrote to be `Established`. Each definition has a number (`OwnCrd::number`)
written with the CRD's `metadata.generation` in `kix.run/definition`
(`<number>/<generation>`); a generation that moved voids the number, and a
CRD without a valid stamp holds number 1. A test pins each definition's
content hash to its number, and another checks that number 1 of Activation
and PackageInstance equals the CRDs that builds applied.

- `head::read(client, cluster)` never waits and never takes the lock (404,
  kind not served or no head, is `None`). `HeadRead::of` is what a plan
  records (`Connected::head`, read in `Planner::planned` by `read_head`, a
  403 leaving it `None`) and what the plan document carries as `head`
  (`PlanHead`, with `LockView` for the holder). `LockView::of(lock, now)`
  computes `seconds_since_renewal` by this machine's clock and
  `probably_dead` past the lease; `kix status` (`ClusterStatus::lock`) and
  `kix plan` print `LockView::describe`.
- `head::take(client, Request { cluster, holder, purpose, activation,
  expect }, clock, on_watch)` creates the CRD and the head when absent, and
  takes the lock. A lock another holder holds is watched (`watch_step`,
  polling every second) for up to `LEASE` (30 s): a change of `renewed`
  refuses (`TakeError::Held`), no change takes over. A repair's lock is asked
  to give way (`waiting`), and a repair that keeps renewing past 60 s
  refuses. A lock held by `request.holder.id` itself is taken over at once:
  CLI ids are random per run (`Holder::cli`), and the operator's
  (`Holder::operator`, `kix-operator/<namespace>`) is stable while the
  operator runs one job per Kix cluster at a time (`Context::runs`). The pure
  `decide(existing, dead, records, lock)` computes what the take writes:
  takeover (dead run's record current: clear; same record as this run:
  continue; another `Deploying` record: `mark_failed`; raise the generation
  unless continued or the dead run was a repair), rebuild from phases (no
  head, no status, or `current` gone or `Superseded`; raises the generation
  and forgets `writer` only when the head had a status), or a phase repair
  (`current` exists without a current phase, or another record has one;
  raises the generation). `finish_take` then marks the record `Failed` or
  repairs the phases through the guarded client, and refuses with
  `TakeError::GenerationMoved` when `expect` is not the head's generation
  (an absent head is generation 0).
- `Lock` renews every `RENEW_EVERY` (10 s) from a background task
  (`renew_loop`, ticking every second). `Lock::guarded(client)` returns a
  `kube::Client` over `Client::send` (`guard.rs`) that refuses every write
  but those to the head (`WritesStopped`) once the lease is lost, the run
  released, or `STOP_AFTER` (20 s) passed since the last renewal, measured as
  the longer of the monotonic (`tokio::time::Instant`) and wall-clock time
  (`Clock::wall`, injectable for tests). For a repair it reads the head before
  each write and yields when `waiting` is set. A successful write sets
  `Lock::wrote`. This client is the one write guard: `CheckedPlan::run` and
  `LivePlan::run` wrap their `KubeResources` client in it, gc and migrate
  write through it, and records through `Records::through`. `Lock::stop_with`
  cancels the run's token when the lease is lost or its deadline passes.
- `Lock::commit(current)` is step 8 of doc 175 §4.5: `current`,
  `generation + 1`, `writer`, keeping the lock. `ActivationRecord::finalize`
  calls it between `Records::record_finish` (step 7: deploy time, receipt,
  `previousActivation`, the revision map, and a cleared `orphansKeptFrom`)
  and `Records::settle_phases`
  (step 9). `DeployRecord::before_prune` renews before the prune.
  `Lock::release` clears the lock, and raises the generation and sets the
  writer when the run wrote and did not commit (a failed run, a `--only`
  deploy that ended `Partial`, gc), never for a repair.

Before planning, a command that will take the lock settles one another run
holds (`head::settle`: nothing when no lock is held, else `take` then
`release`, so a live holder refuses at once and a dead one's takeover
cleanup and generation bump happen before the plan reads state). `kix
deploy` does it in `Planner::run` after the target checks
(`Planner::settling`, reported as `PlanEvent::LockHeld`; the build comes
first because the cluster name comes from it), `kix rollback` before it
reads the current record, gc in `gc::plan::open_records`, and `kix migrate
domain` before its plan pass; none of them in a dry run, and `kix plan` and
`kix status` never. `finish_take` does not count its own corrections as the
run's writes, so a takeover raises the generation once.
`baseline::deploy_in_flight` reads the head: a lock held for anything but a
repair means a deploy is in flight (no warning; the plan's holder line says
the failed fold is skipped), and a `Deploying` record with no lock is
`PlanEvent::DeployInFlight`, worded as left by a Kix without the lock.

Who takes it: `kix deploy` (with and without `--only`) and `kix rollback` in
`deploy::run_deploy_async` after confirmation (`commands/lock.rs`, purpose
from `Command::purpose`, `expect` from `Connected::head`, none for
`--offline`), and `deploy::supersede` after confirmation when a plan with
nothing to do supersedes failed records; `kix gc` (soft and `--full-scan`) through
`RecordRetirement::lock`, bound to the head it read with the records;
`kix migrate domain`; and the operator's `run_reconcile` (`deploy` or
`repair`) and teardown (`teardown`). A held lock makes the operator requeue
after 5 s. `kix deploy --operator`, `kix rollback --operator`, and `kix gc
--operator` take none. `features::HEAD_LOCK` (`head-lock`) on
`kix.run/operator-features` says the operator takes it, and
`operator::require_features` refuses an operator without it.

## Kubernetes version check

A definition may set `k8sVersion`, which the build checks every package's
`meta.k8s.minVersion` and `maxVersion` against. The build carries it, as
written, in `kix-packages.json` as `kubernetes.version` beside `uid`
(`KubernetesBinding::version`, `StoreGraph::kubernetes_version`; absent or
`null` means unset, and nothing is compared).
`kubernetes.versionFrom` beside it names the platform whose interface file
supplied the value through `kix.interface`, which sets it with `mkDefault`;
`eval/cluster.nix` derives it from the option's priority and the loaded
interfaces (`KubernetesBinding::version_from`,
`StoreGraph::kubernetes_version_from`), and the refusal for such a build
(`VersionError::MismatchInherited`) names the platform and offers a new
interface file or an override in the definition.
`cluster::kubernetes_version::check(client, connection, cluster, declared,
platform)` runs right after `binding::check` at three of its sites:
`Planner::run` under `OldSide::Cluster`, `deploy::run_deploy_async` when the
plan did not connect (`CheckedPlan::target_checks`), and the operator's Queued branch
(`plan::check_target`, on the same `kix-packages.json` read as the
binding). `kix plan --offline` does not connect, so it does not
check; `kix deploy --offline` connects after its confirmation and
checks then. `gc` does not run it: the garbage set does not depend on the
version. It reads `/version` once (`kubernetes_version::live_version`,
`LiveVersion { git_version, version }`) and parses `gitVersion` with
`Version::parse`, which drops a leading `v` and anything from the first `-`
or `+` (`v1.31.4+k3s1`, `v1.31.4-eks-2d5f260`, `v1.31.2-gke.1209000`), and
falls back to `major` and `minor` (a trailing `+` on `minor` removed) when
`gitVersion` does not parse or is all zeros, as a development build's
`v0.0.0-master+$Format:%H$` is. `Version::accepts` compares over the parts the
definition writes: `"1.31"` matches any 1.31.x, `"1.31.4"` only 1.31.4; when
the live version is known less precisely than the declared one, the
comparison stops at the parts it knows. `VersionError::Mismatch` carries the
raw `gitVersion` and `Version::suggest`'s value, the live version written as
precisely as the declared one, and its message follows `BindingError`'s
shape (headline, "Nothing was applied to the cluster.", `Why:`, `Next:`);
`VersionError::Read` wraps a failed or unparseable `/version`. `kix plan`
exits as it does on a binding refusal (`PlanError::Target`, exit
1). `rollback::plan_rollback` calls `kubernetes_version::note` instead, which
returns one line on a mismatch and `None` otherwise, including when the
version cannot be read, so the rollback always goes ahead. The operator marks
a refused Queued record Failed (`Records::fail_queued`) and publishes a
`KubernetesVersionRefused` Warning event; a failed read (`VersionError::Read`,
including an unparseable answer) publishes a `KubernetesVersionUnchecked`
Warning event and returns an error, so the record stays Queued and is
retried; an Active record is never checked. `kix status` prints
the live `gitVersion` in its header (`status::KubernetesId`, JSON
`kubernetes.version`). `FakeApi::serve_version` makes
the test apiserver answer `/version`; until it is called, `/version` is 404,
so a test that expects no read fails loudly if one happens.

The DAG-streaming `scheduler` makes each node
eligible the moment its direct predecessors have emitted `Verdict::Ready`
(an autoscaler does not wait for a scale target this deploy leaves unchanged,
and a predecessor with `dependentsWaitFor: "existence"` only has to be applied),
streams independent subtrees through in parallel, and drives the inline TUI
(`--log-format tui`), which draws a live tree grouped by Kix package
(or by namespace with `--group-by namespace`). `rollback`, `gc`,
and the operator all run on the same scheduler and `DeployObserver` stream.

## Platform grant check

A platform's Activation record carries each consumer's grant in
`spec.consumers.<consumer>.grant` (`grantOf` in `kix/lib/eval/consumers.nix`):
the namespace patterns with their `max`, the platform's namespaces that they
match, for the holder of `*` the patterns of the other consumers, the
cluster-scoped objects, and the Pod Security level, quota and LimitRange of
each namespace entry. The entry of an exact name holds what it takes from a
pattern too. The grant leaves out services.
`cluster::platform_grant::check(client, cluster, build)` compares every object a
consumer's build makes with it. Each Namespace must carry the consumer's own
`kix.run/consumer` label and a level no looser than granted, and a
ResourceQuota without scopes must hold each granted key at no more than the
granted amount. A LimitRange must hold the granted `min`, `max` and
`maxLimitRequestRatio`: Kubernetes counts a limit of `0` as 0 in a quota and
runs the container without a limit, and only a `min` refuses it. The amounts
are compared as quantities, so `1000m` is `1`. The library makes the same check at build
time against the consumer's own copy of the interface file, which can be old
or edited.

It runs in `TargetChecks::run` (plan and deploy), in `Planner::rollback`, and
when the operator starts a Queued record. It reads the cluster's own current
record first, so a build that loads no interface file costs one list request.
The outcomes:

- the build is outside the grant, the platform's record does not list the
  consumer, the cluster's record says it is a consumer the platform still
  lists and the build is not that consumer's, or the grant has a shape this Kix does not know: refused with
  `[K8306]`;
- the platform has no current record, the record holds no grant (an older
  library built it, or an older CLI submitted it for the operator without the
  build's `spec`, `Record::has_build_spec`), or the account may not list
  Activation records: `platform_grant::Unchecked`, which the CLI prints as a
  warning (`PlanEvent::GrantUnchecked`) and the operator writes as an Event.
  The check does not stop the deploy;
- any other failed read: the command stops, and the operator tries again.

A grant that is missing is a warning, so a platform and its consumers can move
to a new version of Kix in any order. A grant without a level or quota limits
neither: the platform set none, or an older library built it. The platform's
build warns about a missing level (`library.consumerPodSecurityUnset`) and about
a quota on limits that a pod can get round (`library.consumerQuotaAvoidable`).
Not checked:

- the first deploy of a cluster whose build loads no interface file, because no
  record says that it is a consumer;
- the amount of a LimitRange default, because a container may replace it;
- the version of the Pod Security standards, so a Namespace a package makes with
  an old `enforce-version` skips the rules that later versions added;
- what changes in a namespace after the deploy: a Role in the build may let its
  own pods edit the quota or the Namespace;
- what a deploy deletes, because a consumer may always remove its own objects;
- the operator's redeploy, resume and repair of a record it already started;
- a grant that changes between the plan and the end of the same command.

## `kix plan`: the deploy pipeline as a dry run

`kix plan` is made by the code that deploys. `plan::prepare`
(`commands/plan.rs`) builds and runs `kix::plan::Planner`, which loads the
old side and computes the actions and the engine plan, as `kix
deploy` does; `plan::dry_run` runs `CheckedPlan::dry_run`, the engine
over that plan through `ops::DryRun`, so every SSA and DELETE goes with
`dryRun=All`, and the run has no Activation record, so its lifecycle writes
(begin, checkpoint, stamping, finalize) never happen; `plan::document` turns the result into the `Plan` document.
`kix deploy` runs the same three steps before it asks for confirmation, and
`kix deploy --dry-run` is `kix plan` with the deploy's flags.

- **What the apiserver said.** `ops::DryRun` keeps a `preview::Journal`: for each object the live object and the dry-run result
  (`apply::ApplyPreview`, returned by `apply_resource` only under dry run),
  a replace, a prune answer, or a typed `preview::Refusal` (conflict with
  its owners and fields, webhook denial, ValidatingAdmissionPolicy denial,
  webhook without dry-run support, a webhook whose in-cluster Service is
  missing or refuses the call (`WebhookUnreachable`, with the Service's id),
  validation with `immutable`, forbidden, missing namespace, unknown kind,
  SOPS decryption).
  `CheckedPlan::dry_run` returns it with the result. Under dry run `apply` takes the
  kind from the discovery cache with no refresh and `rediscover` does
  nothing, since a dry run creates no CRD.
- **Every refusal shows.** The plan runs with `OnErrorPolicy::Continue`, and
  under `dry_run` the scheduler promotes the dependents of a failed node
  instead of cancelling them, because nothing a dry run writes persists.
- **Field changes.** `plan::server::Overlay` starts from the package diff
  the deploy prints and replaces each answered object's entry with the
  server's: `field_changes` compares the live object with the dry-run
  result after `comparable` drops server-maintained metadata, `status`, and
  `deprecated.daemonset.template.generation`, and hides Secret values
  and `last-applied-configuration`. `Planned::hide_live_values` has already
  run `owned_view::hide_unbuilt` on both sides of every answer, so an `env`,
  `command`, `args`, or ConfigMap value that no build sets reads as a
  placeholder everywhere in the plan, and lists those the deploy leaves in
  the plan's `live_values_kept`. A deploy of a saved plan compares the
  placeholders, so it does not notice a hidden value that someone edits a
  second time after the plan was approved. A missing live
  object is an addition; an object with no change drops out; a package the
  build comparison called unchanged becomes changed when the server says so.
- **Fields Kubernetes would not keep.** `cluster::kept::not_kept(sent,
  stored)` runs inside `apply::apply_resource` on every apply, dry run or
  real, against the manifest actually sent (SOPS values hydrated, ceded
  fields stripped after a conflict) and the server's answer. It reports a
  field Kix sent that the answer lacks (`dropped`, a field the CRD's schema
  pruned) or holds at another value (`changed`, a mutating webhook), from
  `structural_diff` of the two after `comparable`. A field only the answer
  has is not a finding. Also kept: a zero value (`""`, `0`, `false`, empty
  map or list) on a kind of a built-in group (`types::is_builtin_api`), since Go
  types drop or default it; the same quantity or number in another
  spelling; a Secret's `data` compared by decoded bytes (the manifest
  sent already holds `stringData` as `data`); a list item another stored item of the list
  keeps; a field at or under a path the object cedes (`kix.run/cede-fields`, `[*]` matching any item); `status`; and a namespace on a cluster-scoped object. Secret
  values read `(secret, not shown)`. The findings ride on `ApplyPreview`,
  and `plan::server::not_kept` collects them into the plan's `not_kept` for
  every create and update the dry run answered, leaving out custom resources whose CRD this deploy changes
  (`ChangedCrds`), which were checked against the old schema. The text and
  Markdown print them as a warning after the stops; they neither stop the
  deploy nor count as a change.
- **Objects being deleted.** `apply::apply_resource` refuses to apply onto
  a live object that has a `deletionTimestamp` (`ApplyError::BeingDeleted`,
  with its uid). `DryRun::apply` records that as `DryRunOutcome::BeingDeleted`
  with the live object, and `plan::server::being_deleted` lists each
  `BeingDeleted` or `Replaced` answer whose live object is being deleted in the plan's
  `being_deleted` (`[{resource, since, finalizers, holds_data}]`, from
  `readiness::finalizers_of` and `migrate::may_hold_data` on the build's
  manifest). `fill_checks` fills it, so `kix plan`, the deploy gate, and
  `kix rollback` show it. The text prints it as a warning after the stops,
  and Markdown as its own section. It is not a stop, and it counts as a
  change (`Plan::has_changes`). A plan made while connected writes again
  every object the build leaves unchanged that the cluster no longer holds
  (see "Unchanged objects the cluster lost" below), so the dry run answers
  for it too. `--offline` plans read nothing and see an object being deleted
  only when they write it anyway (changed, or `--reconcile`). The operator
  plans through the same `decide::decide`, which writes an unchanged object
  that is missing or being deleted.
- **Unchanged objects the cluster lost.** Before the check, `Planner`'s
  `read_live` lists every kind of the build once, cluster-wide, with the
  `managed-by=kix` label selector (`inventory::LiveObjects::list`, through
  the sweep's `fetch_parallel`). `decide::decide` writes again an object
  that is absent or carries a `deletionTimestamp`, which the objects check
  accepts as `reapplied`, and `PlanEvent::NotHeld` names those the current
  record names. A kind the account may not list (403) has each object read
  by GET. An object it may not get either stops the plan
  (`PlanError::ReadForbidden`). Any other list failure fails the plan
  (`PlanError::ReadLive`). Each object of the build the listing lacks is
  then read by GET (`LiveObjects::read_unlabelled`), and one that exists
  without the label is held apart: `LiveObjects::get` still reads it as
  absent. The same listing answers
  the Jobs' last runs (`DeployPlan::last_runs_from`), so a connected plan
  reads no Job by GET. `DeployPlan::read_last_runs` (`kix deploy --offline`
  once it connects, and the operator) lists the Jobs' kinds the same way,
  one LIST per kind.
- **Prune deletes that wait.** `PruneGuard::delete` returns the finalizers
  of the object it read (`Pruned::Deleted { finalizers }`, and
  `Pruned::AlreadyDeleting { finalizers, since }` for an object already
  being deleted). `DryRun::prune` records them as
  `PruneAnswer::Deleted(DeleteWait)`. After the dry run,
  `CheckedPlan::dry_run` (`read_prune_controllers` in `planner.rs`) reads,
  for each delete that waits for a finalizer, every controller that
  `scheduler::prune_order(...).controllers()` names, through
  `scheduler::read_controller` (the read the prune makes for a stuck
  delete). `commands/plan.rs`'s `prune_entry` copies them into the
  `PruneEntry` fields `finalizers`, `deleting_since`, and `controllers`
  (`[{resource, state: ready|not_ready|missing|unread, detail}]`), for a
  `delete` fate only. `render::write_prune_waits` lists each delete that
  waits and prints a `!` warning for each controller that is not ready;
  Markdown does the same. A warning does not change the exit status.
  Under `--prune`, `commands/plan.rs`'s `left_behind_of` also takes
  `CheckedPlan::kinds_leaving` (each CRD that an orphan declares, as a
  definition or a `crd-ref` marker, and that nothing else in the old or new
  build declares) and lists the live objects of each kind that the prune
  does not delete (`cluster::left_behind::list`). `prune_entry` puts them on
  the declaring orphan's `PruneEntry::left_behind` (`{kind, count,
  objects}`, at most `LEFT_BEHIND_LISTED` objects, finalizers first), and
  `render::write_left_behind` prints a `!` warning naming them. A kind Kix
  cannot list is skipped with a `warning:` line on stderr. An object the
  prune deletes, or one whose `ownerReferences` reach one, directly or
  through other listed objects, is not left behind
  (`left_behind::left_behind`), since Kubernetes deletes it with its owner.
  After the run, `deploy::run_deploy_async` lists the same kinds again
  (`commands::plan::left_behind`) and prints
  `render::left_behind_after_prune` after the summary, or puts them in the
  JSON summary's `left_behind`. `kix plan --read-only` and `kix diff`
  against the live cluster refuse `--prune`, since a prune is checked with
  dry-run deletes, but they read the same listing (`diff::left_behind_of`,
  from `kix::plan::kinds_leaving` over the live objects before
  `set_aside_left_earlier`) and put it on their `kept_warn_only` prune
  entries.
- **Not checked.** `cluster::classify::classify` sorts the answers into
  `Verdict::Accepted`, `Refused`, and `NotChecked { reason, because }`.
  `kix plan`, the deploy gate, saved plans, and `kix rollback` all call it.
  Not checked: an unknown kind whose CRD the build brings, as
  `crd_created_by_this_deploy` for a CRD manifest of that group and kind and
  as `crd_installed_outside_kix` for a `crd-ref-*` import marker for a CRD in
  its API group, and as `crd_installed_by_kix` for one of Kix's own kinds,
  whose CRD `own_crds::all()` gives and the deploy installs when it takes the
  lock (`classify::InstalledKinds`, one `CrdSource` per kind; a CRD the build
  carries wins), an unknown-kind, invalid, or other refusal of an object whose CRD
  the dry run would change (`ChangedCrds`: the object was checked against
  the CRD now served), a missing namespace the build creates, a webhook
  without dry-run support, and a webhook that could not reach a Service
  when the plan applies that Service or another object of the package that
  owns it (`kix.run/package`). An unreachable webhook the plan does not
  repair is a refusal whose message names `--reconcile`. `plan::document`
  adds a node the engine never tried. A first deploy is mostly this. Every
  `ResourceIo::replace` first asks Kubernetes about the new object
  (`KubeResources::check_new`): a dry-run create under a temporary name
  (`resources::under_temporary_name`, `<name>-kix-dry-run-<5 hex>`), because
  Kubernetes cannot dry-run a create of a name that exists. A real run
  deletes only after that check passes, so no `--on-error` mode, saved plan,
  or operator run deletes an object whose replacement Kubernetes refuses.
  Under dry run the delete is sent as a dry run too. The answer is `DryRunOutcome::Replaced { live,
  not_kept }` or a `Refusal`, and the engine gets `ReplaceError::Checked`
  for a refused create. A clash with another object of the same name is not
  checked, and the plan says so (`plan::TEMPORARY_NAME_NOTE` in `kix-cli`).
  A replaced object stays in `packages` as changed, with the build
  comparison's field changes.
  A conflict with another Kix cluster's manager keeps the apply's own
  classification (`preview::Refusal::of_apply` turns
  `ApplyError::KixClusterConflict` into `Refusal::KixClusterConflict` with the
  `[K5636]` message), so the plan lists it under `admission` with reason
  `kix_cluster_conflict`, not under `conflicts`.
- **Deploy stops first.** When the plan has a conflict, a refused write, or a
  refused prune delete and `--on-error stop` (the default), `kix deploy`
  exits 1 before applying anything. `--on-error continue` applies the rest.
- **Exit status.** `kix plan` exits 0 when nothing would change, 2 when
  something would (a prune `delete` fate counts, `Plan::has_changes`), and 3
  when the deploy would stop (a refusal, a
  stateful migration, a replace that deletes data and an object whose data
  version goes back included, without `--accept-migrations`, or a data
  migration in `kix-upgrade.json` that `kix deploy` would refuse on,
  `upgrade::Unacknowledged`).
- **Offline.** `--offline` connects to nothing: the plan
  compares the cached build with the new one, `made_by: builds`, and every
  write-path check, and drift, is `not_checked` with reason `builds_only`.
  The plan is a preview. Once `kix
  deploy --offline` is confirmed and connects, and before it takes the lock,
  `Planner::recheck` plans the same manifests again from the live cluster
  with the one planner (its ledger from revisions, or from the notes for a
  Kix cluster not migrated, which also plans the migration writes). The two plans must write and delete the same objects
  (the tuple `objects::digest` hashes). A delete the live plan drops because
  another Kix cluster still deploys the object is not a difference. A write
  the live plan labels `RevertsDrift` is always a difference, even when the
  confirmed plan writes the same object, because the offline plan could not
  show the drift. When
  they differ, `plan::offline::OfflinePlanDiffers` lists what each plan
  writes or deletes that the other does not, each write with its reason,
  and nothing is applied. When they agree, the run uses the live plan, so
  it supersedes the records it takes in and binds the lock to the generation
  it read. No one asks the API server what a forced apply takes
  (`CheckedPlan::ask_takes_back`), so the run forces nothing unless
  `--force-conflicts` is given. A saved plan made with
  `--offline` and applied with `--offline` goes through the same check.
- **Progress.** With `-o markdown`, `main`'s `output_mode` sets
  `progress_on_stderr` for `plan` and `deploy --dry-run`, so the `crate::say!`
  progress lines of `prepare` go to stderr and stdout is the Markdown alone.
  `kix plan -o json|yaml` is refused without `--read-only`, pointing at `--out`.
- **Saved.** `--out F` makes the document at `Detail::Manifests` and writes
  it with `crate::plan::save`: `kix::plan::file::write` to a temp file
  beside `F`, `PlanFile::verify` of it, then a rename, as `write_build`
  does for bundles. `kix diff --out` and `kix plan --read-only --out` do the same, then cuts the printed
  document down to its `--detail` (`Packages::take_manifests`,
  `Packages::drop_field_changes`).

- **Partial deploys (`--only`).** `PlanArgs::only` (`--only <ns>/<instance>`,
  repeatable) is `PlanFlags::only`, sorted and deduplicated by `Planner::new`,
  so `kix plan --only` is `kix deploy --only`'s plan and a saved plan made with
  other names is refused by `saved::flags_for`. `Planner::check` builds the
  whole build's plan, then `select_only` (`planner.rs`) keeps the objects the
  build's package index lists under each named instance (its PackageInstance
  and `PackageNode::resource_paths`; the PackageInstance itself depends only
  on its namespace and its kind's CRD), their transitive predecessors, and
  every object of each instance one of them belongs to, repeated until
  nothing is added (`DeployPlan::retain_closure`); objects of no instance are
  taken one at a time. The instances pulled in are `CheckedPlan::needed`
  (`Plan.only_needed`), and `status.partial.only` records named and needed
  (`applied_instances`). It narrows the package diff to them
  (`PackageDiff::retain_objects`: no removed packages, no record rotation),
  drops the orphans, kept orphans, and the Failed records to supersede, and
  counts what it left as `Plan.left_alone` (`LeftAlone { writes, orphans }`).
  The objects check then holds the narrowed plan to the narrowed diff.
  Refusals: no current record (`PlanError::OnlyFirstDeploy`), a current record
  the operator deployed, which it would repair over the partial deploy
  (`PlanError::OnlyUnderOperator`), a name the build
  lacks (`PlanError::UnknownInstances`, listing the closest names), `--prune`
  (`commands/plan.rs`'s `refuse_with_only`), and `--operator`
  (`refuse_only_by_operator`). `CheckedPlan::run` passes
  `scheduler::Ending::Partial`, so after the nodes the engine calls
  `DeployRecord::end_partial` (`Records::end_partial`) instead of stamping,
  pruning, and finalizing; a failed node aborts the record as usual. The
  record becomes `Partial` (`PHASE_PARTIAL`, `phase_on_end_partial`) with
  `status.partial = { only, at }`; a record that is already current keeps its
  phase. `status.partial` is present exactly when the phase is `Partial`:
  `begin_deploy` clears it for every run and returns the earlier `only` list,
  which `ActivationRecord` joins with this run's for `end_partial`, so a run
  that stops ends `Failed` with no `status.partial`. `requeue`,
  `finalize_deploy`, and `supersede` clear it too. `Record::partly_deployed`
  is the one check for a Partial record. `Record::is_stopped` is the one
  check for a record whose deploy stopped (`Failed` or `Partial`):
  `Records::stopped`, `CurrentDeploy::stopped`, and the plan's `Ledger::of`
  all use it, and the plan folds both phases into its baseline the same
  way (`baseline::load_failed`). `kix status` warns about each of them
  (`ClusterView::stopped`, `stopped_deploys` in its JSON) with how many live
  objects still hold what it applied, and `kix history` lists them
  (`stopped` in its JSON). The operator queues a
  `Partial` record again on a new `spec.request`, as a `Failed` one.
  `RunEnd.current` is false, so the local activation cache keeps the old
  build. The run holds the deploy lock like any deploy, so two `--only`
  deploys of one build run one after the other; it never commits, and its
  `Lock::release` raises the generation and sets the writer, leaving
  `status.current`.

**Plan files** (`kix/src/plan/file.rs`; the module doc is the
specification). A `.kixplan` is a `kix-container` file: frame 0 the
`Header` (`format` `kixplan`, `version` 1, `plan` at `--detail fields`,
`graph`, a `GraphListing` from `file::graph_of`, which is `kix graph
-o json`'s shape, `shown`, by object id the package key that lists it
(`Packages::take_manifests`; `_cluster` for `cluster_level`, the package it
moves to for a moved object), the SHA-256 of its old and new manifest file,
and its `Rollout`, and `files` as `[sha256, size]` sorted),
then the manifests as compact JSON, each the `--detail manifests` side as
shown (secrets hidden, whole up to 3 MiB, the apiserver's request limit), named by its SHA-256. `write(plan,
graph, out)` takes the manifests out of the plan (`take_manifests`) and
computes `rollout` (a Deployment, StatefulSet, or DaemonSet with a
`$.spec.template.` field change is `restart`, or `on_delete` under that
update strategy; moved from Kix Enterprise's `pods()`). `PlanFile::open`
reads the seek table and the header, counts the header's JSON values
before parsing it (`MAX_HEADER_VALUES`), refuses a `plan.schema_version`
other than `SCHEMA_VERSION` (`WrongSchema`) before parsing the rest, since
another version's plan may not parse, and checks the file list;
`PlanFile::verify` also reads every file once, checks each against its name
and that it is JSON, and gives the whole file's SHA-256; `old_manifest`,
`new_manifest`, and `file` read one manifest, checked. The caps are in the
module doc. `kix deploy --plan` loads with `verify` and uses `header.plan`;
`plan_sha256` is `sha256:` and that hash. The header's JSON Schema is
`kix-cli/schema/kixplan.schema.json` (same `schemas` test).
`kix/tests/fixtures/plan.kixplan` is the plan file of `file.rs`'s test
plan, and a test fails when Kix writes it differently
(`KIX_WRITE_FIXTURES=1 cargo test -p kix-lib plan::file` rewrites it).

The document (`kix/src/plan/document.rs`, `Plan`) is the one shape a plan
file holds and `kix diff` and `kix plan --read-only` print for `-o json` and `-o yaml`: `schema_version`, `made_by`
(`dry_run`, `live_read`, `builds`), `kix` (`KixBuild`: crate version and the
binary's store path), `cluster`, `build` (`Build::of`: result directory and the
Activation record's identity hash), `deployed` (`DeployedBuild`: `kix plan`
from `Planned::baseline`'s Active record, `kix diff` from the old side's record), `head` (`PlanHead`: the deploy lock's generation, current record, and holder as `kix plan` read it; `null` otherwise), `flags`
(`PlanFlags`, `kix plan` only), `packages` (typed), `objects_digest`, `objects` (see "Writes the
plan shows" below), and `migrations`, `conflicts`, `admission`,
`drift`, `prune`, and `readiness` as `Checked<T>`, serialized
`{"status":"checked","items":[...]}` or
`{"status":"not_checked","reason":"builds_only|read_only|deployed_build_unavailable|not_previewable"}`,
plus `not_checked` objects, `drift_unchecked` (left out when 0),
`not_kept` (`[{resource, path, change: dropped|changed, sent, stored}]`,
`kix plan` only, left out when empty), `being_deleted` (`[{resource, since,
finalizers, holds_data}]`, `kix plan` only, left out when empty),
`live_values_kept` (`[{resource, path}]`, `kix plan` only, left out when
empty), and `warnings` (the new build's
`Build::warnings`, `LibraryRecord`s, left out when empty; `kix plan -o
markdown` renders them with `render::render_warnings_markdown`). `--detail plain|fields|manifests` on `kix diff` and `kix plan --read-only`
(default `plain`) sets how much `packages` says about each change (see
`plan/mod.rs` below); a plan file holds `fields`, with the manifests as
files. Its JSON Schema is committed at
`kix-cli/schema/plan.schema.json`, beside the CLI that prints the document;
`schemas` in `kix-cli` fails when the type and the file differ
(regenerate with `KIX_WRITE_SCHEMAS=1 cargo test -p kix-cli
schemas`, and set `SCHEMA_VERSION`, a `YYYY-MM-DD` date string, to the
day's date when a change is not backward compatible). `kix::plan::server`'s tests and the kind integration
test check that a plan and a diff against the same live state list the same
objects, and that a plan writes no record.

**Kept-orphans size** (`planner::check_kept_orphans_size`). Before the lock,
the plan builds the kept-orphans revision the run writes when it goes as
planned (`ops::kept_orphans_revision`, the one builder, which
`write_kept_orphans` also uses): every orphan the prune does not delete, and
with `--skip-orphan-check` the shared orphans too. It refuses with
`PlanError::RevisionTooLarge` when that revision is too large. Orphans that
`--prune` deletes do not count, so the remedy is never blocked. The carried
revision of an offline plan is not known at plan time and is left out.

**Writes the plan shows** (`kix/src/plan/objects.rs`). People review the
package-grouped `PackageDiff`; the engine runs the flat `DeployPlan`.
`Planner::plan` joins them before the dry run, so `kix plan` and `kix
deploy` both refuse, naming the objects, a build whose plan leaves one out:

- *Writes* (W): every `ChangeAction::Apply` node of the engine plan, and
  every `Skip` node with a `rerun` manifest (a probe Job the engine may
  create again), as (`ResourceId`, store hash of its file). The file is the
  one `new_graph.resources` holds for that id; an id in no file or in two
  files is refused. Hashes come from store paths, not stamped annotations.
- *Shown* (P): `PackageDiff::shown`, filled by `diff_graphs` from the same
  package nodes it lists: every object of an added package, its
  PackageInstance included; the added, modified, and dep-affected
  resources of a changed package and of `cluster_level`; and the new
  Activation record. A package whose PackageInstance changed alone is
  changed. Each write must be in P, or be a *re-apply*: a file that the
  Active closure, a failed closure, or a kept closure already holds for the
  same id (`--reconcile`, the repair of a stopped deploy, a rerun Job).
  Re-applies add no object and no file the cluster's recorded builds lack.
- *Deletes* (D): the orphans the prune deletes under `--prune`
  (`deletes_of`: not `KeptWhenRemoved::never_pruned`). Each must be removed in the diff
  (`Shown::deletes`, kept and shared ones aside) or, when the plan read the
  cluster, in its `prune` section.
- Outside the check, because Kix writes them and no build file describes
  them: the Activation record's lifecycle writes and the records it
  supersedes, the migration write (counted in the plan's
  `metadata_rewrites`), the empty apply that releases a shared orphan,
  `--record-annotation` (never a key under Kix's domain, a subdomain of
  it, or a retired one: `Planned::annotate_record` refuses those, since
  Kix reads them off the record), the `kix.run/*` stamps, SOPS values decrypted into
  a Secret from the source file its store path names, and the delete before
  the plan replaces a write.
- Not in the plan at all: the Activation and PackageInstance CRDs, which
  builds of earlier releases carry. The program installs them
  (`own_crds`), and every loaded build (`eval::stamp`), live sweep
  (`inventory::sweep_managed`), snapshot (`serialize::load_manifests_from_dir`),
  upgrade comparison (`upgrade::compare::load_dir`), revision read
  (`Revision::from_object`), conversion of an older record
  (`revision::convert`), and status view (`observe::view`) leaves them out
  (`lifecycle::is_kix_crd`). An earlier release recorded them as objects of
  a deploy, so without the last three, plans and `kix gc` would list them as
  kept orphans and `kix status` would report them missing.

- **Adoptions.** `decide::decide` lists as `Adopted` each object of the
  new build that is on the cluster, not being deleted, and that no other
  Kix cluster's record claims (`Tenancy::owners_of`): labelled and not
  deployed by a record of this cluster that is not Superseded
  (`Tenancy::still_deploys`), or held apart by `read_unlabelled`. The
  object's own field managers do not count, since whoever made it chose
  them, and the record hash it carries counts only for a record not yet
  Superseded. An object `read_unlabelled` may not GET reads as unread, which
  stops the plan (K9557). Activation
  records and Kix's own CRDs are never adopted. `CheckedPlan::adopts` keeps
  the ones the engine plan writes (a deploy with `--only` adopts only its
  instances), and the document carries them as `adopts`, with each live
  `uid`. `saved::compare` refuses (`Rule::NewAdoption`) a deploy that would
  adopt an object the reviewed plan did not list with the same uid, or
  remove a field from it that the plan's `removes` did not list. A plan
  file without the section reads as `not_checked` with reason `older_kix`,
  and the rule is skipped; `saved::unusable` accepts that only from a Kix
  of 0.14.0 or earlier, so removing the section from a newer plan does not
  turn the rule off.

- **Takeovers.** Before the first apply to an adopted object, the run moves
  the installer's entries in `managedFields` (`helm`, `helm-controller`,
  `kustomize-controller`, `argocd-controller`, `kubectl-client-side-apply`,
  and `kubectl`) to this Kix cluster's manager (`cluster/handover.rs`). The
  apply then removes each field those entries held that the build does not
  set and no other manager holds. Ceded fields stay with the installer, and
  so does an entry written through another API version than the build's.
  Without `--force-conflicts`, a value the installer holds and the build
  changes is a conflict, asked with an unforced dry-run apply before the
  move. A dry run cannot chain the two writes, so `handover::target`
  computes the object they leave, and `handover::preview` sends it as a
  dry-run JSON patch for the API server to default and check. The answer is
  the object's dry-run result. `CheckedPlan::dry_run` writes the paths that
  go into each adoption's `removes`. The run computes the list again from
  its own read and fails with `ApplyError::RemovesMoreThanPlanned` when a
  path is new. After the move it asks the API server the same with a dry run
  of the apply itself, before it sends the apply. An adoption no dry run asked about (`Removes::Unasked`), as
  with `--offline` or in the operator, moves nothing, and the object keeps
  those fields. A run that stopped between the two writes leaves the fields
  under Kix's manager on an object without Kix's label
  (`handover::interrupted`). The next plan lists them, and a run without a
  dry run stops instead of removing them. An adopted Secret or ConfigMap that
  loses a key (`Plan::loses_values`) leads the plan with the prune deletes
  that delete data.

The result is `CheckedPlan::objects`, which the document carries as
`objects` (`writes[]`: `kind`, `namespace`, `name`, `store_hash`,
`package`, and `change` = `added|modified|dep_affected|reapplied|if_last_run_failed`, the last for an unchanged Job under `kix.run/rerun`, which the deploy writes only if its last run failed and which `CheckedPlan::read_last_runs` relabels `reapplied` when it did; `WriteChange::certain` leaves it out of the text plan's count and the dry run's progress count; `deletes[]`:
`kind`, `namespace`, and `name`; each sorted) and `objects_digest`
(`plan::objects::digest`): `sha256:` and the hex SHA-256 of the compact JSON
`{"writes":[[kind,namespace,name,store_hash,package],...],"deletes":[[kind,namespace,name],...]}`,
each list sorted by its strings in byte order, `change` left out. The
dry-run overlay can drop a write the apiserver says changes nothing from
`packages`; `objects` still lists it. The text plan prints the counts, the
digest, and how many writes are re-applies. `kix diff` and
`kix plan --read-only` plan no deploy, so both fields are `null` there.

**Three-way labels** (`kix/src/plan/origin.rs`). With the deployed build's manifests
each field change gets `labels`: `intended` where the deployed and new
builds differ (by path overlap with `structural_diff(deployed, new)`),
`reverts_drift` where the live object differs from the deployed build and
the deploy applies the object, `drift_kept` where it differs and the deploy
skips the object (unchanged object hash; `--reconcile` applies it).
In a plan, drifted fields go to the `drift` section with the managers
(`drift::foreign_owners`) that own them live. A plan labels what it applies;
`kix plan --read-only` labels against the live view (`origin::label_live`), and only on
an object `drift::check_object` finds drifted, and `--from <build>` labels
everything `intended` (`label_builds`). Without the deployed build (its store
path is not on this machine) nothing is labelled. The read-only plan's `drift` section
needs no build: `origin::live_drift` lists, for each live object
`drift::check_object` finds drifted and the new build contains, every field a
manager other than Kix changed or took over (`drift::foreign_fields`, leaving
out fields Kix's `Apply` entry still owns) that the new build sets, an
unrecorded `/scale` write, or one `$` entry when no field can be named. Its
paths use the diff engine's spelling (`containers[web]`, through
`ForeignField::diff_path`), like the field changes. `drift_unchecked` counts
the objects the check cannot judge (no known applied hash, or no Kix
`managedFields` entry), and the text and Markdown print one line for them. A
drift entry another manager owns at a value other than the deployed one says
the deploy stops on an ownership conflict, unless the plan forces conflicts. A field another
manager took shows as an ownership conflict in a plan unless
`--force-conflicts`, under which it shows as `reverts_drift`.

## Where things live

### kix-cli (`kix-cli/src/`)

- `client.rs`: `connect(&LazySession)`, which prints `Connection::connecting` and returns the session, for the commands that change a cluster outside the planner (rollback, gc, migrate, deploy `--offline`, and `--operator` through `operator::connect_and_verify`). `CommandContext::session()` returns the command's `LazySession`, made in `CommandContext::new` from `--context` and `ResiliencePolicy::from_env()`; the cluster name lookup, the planner (`OldSide::Cluster`), and every command share it, so one command builds one client
- `plugin.rs`: `kix NAME ARGS…` execs the first executable `kix-NAME` in an absolute PATH directory (NAME letters, digits, `-`, and `_` only), git-style: no plugin ABI. The global flags given before NAME reach it as the `KIX_*` variables Kix reads them from, `--no-color` as `NO_COLOR`, `-o` as the first two arguments `--output FORMAT` (Kix reads no variable for it), and `KIX_BIN` names the running `kix` binary, so a `kix` subprocess the plugin runs has the user's flags. An `--override-input` value with whitespace is refused there, since the variable could not carry it. A name that is no plugin gets clap's own unknown-command error. Tested with shell-script plugins in `tests/plugin_test.rs`
- `main.rs`: selects the Kix version, parses the command line, refuses a removed command or flag and an `-o` format the command does not print (`check_format`, `[K2184]`), sets up logging and output, and calls `dispatch::run`. It is the only caller of `std::process::exit` apart from `interrupt.rs`: `kix-cli/clippy.toml` bans it everywhere else
- `interrupt.rs`: `cancel_on_interrupt(&CancelToken)`, which `kix deploy` and `kix plan` call before a run. The first Ctrl-C or SIGTERM cancels the token with the reason `interrupted` or `terminated`, a second one exits with code 130, and an interrupt while no run watches exits with the signal's shell code (Tokio never restores the OS default handler). The library never ends the process: `kix`, `kix-core`, `kix-bundle`, and `kix-container` each have a `clippy.toml` that bans `std::process::exit`, because the operator embeds the library too
- `dispatch.rs`: `Command::format_mode` maps the parsed command to a `FormatMode`, one variant per way a command prints (`Plan` and `PlanReadOnly`, `Deploy`, `DeployDryRun`, and `DeploySavedPlanDryRun`, and one for each other command), or `None` for a plugin, which gets the format as `--output FORMAT` in front of its arguments from `plugin.rs` and decides for itself. `FormatMode::formats` lists the mode's `-o` formats, its default first; `path` names its command path, `flags` the flags that select it as a user types them, and `hint` the advice a refusal adds. Every one of these is an exhaustive `match`, and the `format_modes!` macro builds `FormatMode::ALL` from the same list as the enum, so a new command or mode does not compile until it says what it prints. `Command::formats` reads the mode of the parsed command, and `Command::help_formats` gives each command path every format its modes list, each as a `HelpFormat` with the flags it needs (`None` when a mode without flags lists it). `dispatch::reads_output` says whether a command path shows `-o` at all: when it or a subcommand prints more than text. `src/cli/scoped.rs` (`output_arg`) puts the formats in that command's `-o` help through `FormatParser`: a value parser that still parses every format, so `main` refuses the others with K2184, and marks the formats the command does not print hidden, so `--help`, shell completions, and `cli_surface.snap` list only the ones it prints. When a format needs flags, `output_arg` hides clap's list and writes the formats and their flags into the `-h` and `--help` text, so the help never offers a format without the flags it needs; `dispatch::tests::help_agrees_with_what_each_command_accepts` checks the help against `formats`, and `modes_and_command_paths_agree` checks that every command path in clap's tree has a mode and every mode's path is a command. `Command::needs` says what each command needs before it runs (`Needs::Nothing`, or `Needs::Project`: the deploy acknowledgement check, a valid cluster name, the builder from `kix.toml`, and a Kix runtime from this release), and `dispatch::run` sets that up and calls the command from one `match`. `Needs::Nothing` is for commands that must work where a project cannot load: `status`, `pin`, `upgrade`, `doctor`, `self`, `completions`, and plugins. Every command gets a `CommandContext`, whose evaluator (`ctx.evaluator()?`) and Tokio runtime (`ctx.runtime()?`) are made on first use
- `exit.rs`: `Exit`, every exit code `kix` uses with its meaning. 0 success; 1 failure or refusal, including a command line clap cannot parse, a removed command or flag, and an unsupported `-o` format; 2 the command finished and found something to look at (`kix plan` changes, `kix diff` and `kix plan --read-only` differences, a problem `kix status` found), except a failed `kix upgrade` build, the one documented exception; 3 a plan that would stop, or an upgrade a person must review; 4 a stale saved plan. A command returns `miette::Result<Exit>` (or `Result<()>`, which means success). A helper that stops the command after printing why returns `Err(Stopped(exit).into())`, and `main` exits with that code without printing more. Any other error prints its report and exits 1. Exit codes are a public API, so a new meaning is a new variant and a change record
- `removed.rs`: `COMMANDS` and `FLAGS` list what a release removed, with the replacement and the change record id. `cli::command()` registers each as a hidden stub, so clap still parses it and a removed command does not reach the plugin lookup, and `main` returns `Removed::refusal()`, a miette error that prints like other refusals (``[K1234] `old` was removed.`` with ``help: Use `new` instead.``), and exits 1
- **Adding a command**: add its arguments to the group's file in `cli/`, a variant to `Command` in `cli.rs` (and its cluster to `Command::cluster_name`), the flags it reads to `SCOPED_GLOBALS` in `src/cli/scoped.rs`, an arm to `Command::needs`, `Command::format_mode`, and the `match` in `dispatch::run`, and a `FormatMode` variant with its formats and command path. The compiler enforces the `dispatch.rs` matches, and `dispatch::tests::modes_and_command_paths_agree` fails for a command path no mode covers. A command that prints data returns a type that implements `CommandResponse` and prints it with `output::result`; add its schema to `schemas.rs`. Then accept the new `cli_surface.snap`
- **Errors and tests**: a new behaviour test asserts structure, such as the exit code, the JSON fields, or the error variant, never the wording of a message. Message wording is checked with `insta` snapshots, so a copy edit updates a snapshot instead of breaking tests
- `cli.rs` and `cli/`: all clap command/flag definitions. `cli.rs` holds `Cli`, `GlobalArgs`, and the `Command` enum, and re-exports the argument structs from one file per group of commands (`src/cli/deploy.rs` for `DeployArgs` and `RollbackArgs`, `src/cli/plan.rs` for `PlanArgs` and `DiffArgs`, and so on). `GlobalArgs` includes `--no-cache` to bypass the eval cache (forces fresh Nix evaluation every time; with `--override-input`, `LocalBuilder::source_fingerprint` returns no fingerprint, so the cache is neither read nor written) and `--override-input <NAME> <URL>`, a repeatable global flag mirroring `nix --override-input`. Each `(name, url)` pair is forwarded verbatim to every `nix` subprocess Kix spawns (`flake show`, `eval`, `build`), so callers can repoint flake inputs without mutating `flake.nix`/`flake.lock`. The docs captures pipeline relies on this to pin kix-examples' `kix` input at a known store path during sandbox-free regeneration. Paired via `GlobalArgs::input_overrides()` into `Vec<(String, String)>` and applied through `LocalBuilder::apply_overrides(&mut Command)` plus an `input_overrides` slice on `Build::of_flake`. `-o`, `--context`, `--flake`, `--no-cache`, and `--override-input` are global, but `SCOPED_GLOBALS` (`src/cli/scoped.rs`) lists which commands read each of the last four, and `dispatch::reads_output` decides `-o` from each command's formats; `cli::command()` (used by `main.rs` and `completions`) gives every other command a hidden copy, so its `--help` omits the flag while parsing still accepts it anywhere on the line. A new command, or a command that starts reading one of these flags, needs an entry there; the `cli::scoped::tests` check that every entry names a real command and that every command still prints `--help`. Every global flag except `-o` and `--no-color` also reads a `KIX_*` variable (`KIX_FLAKE`, `KIX_CONTEXT`, …; `-q` and `--no-cache` read theirs with `FalseyValueParser`). `-o` reads none. `KIX_OVERRIDE_INPUT`, names and URLs separated by spaces, is read by `main::override_input_from_env` when the flag is absent, not by clap: a value delimiter would split the flag's own values, and a `path:` URL may hold a space. `Command::Plugin` is the external-subcommand arm: any name that is not a command.
- `plan/mod.rs`: the text and Markdown of a `kix::plan::PackageDiff`, for deploy, gc, diff, plan, and rollback: `print_checked()` for the plan a deploy or rollback prints before its prompt (the namespace-grouped changes-only `render_package_plan()`, `render_plan_summary()`, the reruns, the replaces, and the orphans, in one `output::progress_text` call that `-q` does not silence), `print_never_pruned()` for the "Kept on the cluster" list that gc and deploy's plan print under it, `print_replaces()` (one `↻` line per object the plan replaces for a fixed field: the fields, what happens to the objects it owns, and whether it deletes the data it holds), and `render_package_diff_markdown()`, the Markdown `kix diff` and `kix plan` print and the CI PR-comment GitHub Action reads. The text plan marks a kept resource `! ... (kept)` and markdown lists it under "Left the build, never deleted automatically"; text and markdown show `(N removed, M kept)` for a removed package that leaves kept resources. The text plan hides the same secret values as the JSON (`kix::plan::without_secrets`), and prints each field change's drift label (`render::label_tag`) when `PackageDiff::labelled`. `kix_build()` is the `KixBuild` every plan document names: this binary's own crate version, which `Plan::new` takes. `schemas.rs` holds the committed-schema tests of the `Plan` document, the deploy log, and each command's JSON and YAML output (`kix-cli/schema/<command>.schema.json`, generated for serialization, so a field left out when empty is not required)
- `plan/progress.rs`: `print`, which prints each `kix::plan::PlanEvent` the planner reports as the commands that plan always have (`crate::say!` for progress, stderr for warnings, which a build that will not load prints even under `--quiet`). `plan/mod.rs` also holds `print_checked` (the package plan, its summary, the Jobs that run again, and the orphans, which `kix plan`, `kix deploy`, and `kix rollback` all print through it), `orphans_fate`, `render_plan_orphans` and `KEPT_ORPHANS_HINT` (the orphan lines of deploy's, plan's, and rollback's plans) and `print_shared` (the orphans another Kix cluster still deploys)
- `plan/render.rs`: text and Markdown for the sections below the package list: refused writes, drift, prune fates the dry run found, objects not checked, and the footnote saying what the document did not check. `write_sections` writes the sections that both forms share: each builds `Entry` values, and `write_section` prints them as `Form::Text` or `Form::Markdown`, so advice added for one form is in the other. The file also holds `render_comparison`, the text of a saved plan's `Comparison` that `kix deploy --plan` prints
- `output.rs`: the run's output `Mode` (`-q`, the format with each command's default, and whether progress goes to stderr), set once by `init` from `main`'s `output_mode`; `say!` and `esay!`, the progress lines `-q` silences (`say!` on stdout, or stderr beside a document); `progress_text()`, `print!` by the same stream rule as `say!` but not silenced by `-q`, for rendered blocks such as the deploy's plan; `result()`, which prints a `CommandResponse` in the run's format; `unsupported_format()`, the refusal `main` prints for a format a command does not print; `spinner()`, the stderr spinner `-q` and a non-terminal stderr turn off; `shows_prompt_subject(skips_prompt)`, which says whether a command prints what its confirmation prompt asks about: always without `-q`, and under `-q` whenever the prompt will be asked (no `--yes` or `--dry-run`, and an interactive stdin). `kix deploy` and `kix rollback` print their plan through it, and `kix gc` its delete lists; the plan printers in `plan/mod.rs` and `commands/plan.rs::print_text` use `progress_text` so the caller alone decides. `library_warnings()`, which prints a build's library warnings to stderr even under `-q`, called only by `commands::build_flake`, `CommandContext::eval_cluster_or_suggest`, and `commands::read_bundle`, so every command that evaluates or reads a build shows them (`kix check` lists them in its own output); color helpers (`green`/`red`/`yellow`/`dim`/`bold` → `Cow<str>`), `is_interactive()`, and the `CommandResponse` trait: `Serialize + JsonSchema` for JSON and YAML, `text()` for people, and `render()` overridden for another format (`build` YAML, `check` SARIF, `graph` tree and DOT, `diff` Markdown). `Standard` wraps a document a published standard defines (CycloneDX, in-toto). `kix plan` and `kix deploy --dry-run` still print their text and Markdown directly, and `kix plan`, `kix deploy --plan`, and `kix pin` read `format()` themselves
## First contact: proving the cluster is there

`Client::try_from` never touches the network. Before opening a session ran a
probe, that meant an unreachable cluster hung the *first request* instead of
erroring, and the `"failed to connect to cluster: {e}"` message at all sixteen
call sites was dead code: no error was ever produced for it to print, because
nothing had tried to connect.

There are two failure shapes and they have different owners.

1. **The connect never completes, or is refused.** The transport's
   `connect_timeout` bounds it and knows the cause ("tcp connect error:
   Connection refused", "deadline has elapsed"). The probe's only job is to add
   the endpoint on the way out, which kube alone never does
   (`FetchError::ConnectFailed`).
2. **The connect succeeds and the endpoint then says nothing.** No connect
   timeout can ever fire on this one. Over HTTPS the TLS handshake usually
   turns it into shape 1, but a load balancer that terminates TLS in front of a
   wedged apiserver does not. Only the probe's own deadline bounds it
   (`FetchError::Unreachable`).

The two deadlines are deliberately unequal (`connect_timeout + PROBE_GRACE`) so
they cannot race for the error message. An earlier draft made them equal and
`Unreachable` became unreachable: the transport's deadline always won.

The probe rides the real client with the `FirstContact` extension set, which
drops the retries for that one request. They exist to carry a deploy through an
apiserver restart, not to spend eighteen seconds proving a refused port is
still refused. Riding the real client also means the connection the probe opens
is pooled and reused by the discovery calls that follow, so the probe is a
pre-warm rather than a tax: measured against stage1 and stage2, the median cost is
0.3s and 0.0s. A separate probe client cost ~0.6s on both, all of it a second
TLS handshake thrown away.

Any HTTP response passes the probe, including 401, 403, and 404. That rule is
what stops the probe becoming a failure mode of its own on a cluster where the
account cannot read `/version`: an endpoint that answers at all is alive, and
the real call gets to report the real error. `KIX_PREFLIGHT=0` skips the probe
entirely and restores the previous behaviour.

| endpoint | before | after |
|---|---|---|
| refused port | ~18s, "connection refused" | **0.1s**, endpoint named |
| blackholed address (HTTPS) | 15s, `ServiceError: client error (Connect)` | 15s, endpoint named |
| accepts, then silent (TLS terminated) | **120s**, no endpoint | **20s**, endpoint named |
| stage1, reachable | 4.95s | 5.25s |
| stage2, reachable | 4.60s | 4.58s |


## Baseline: what a plan compares against

### The one planner (a Kix cluster read from revisions)

For a Kix cluster read from revisions (`Tenancy::own_source() ==
Source::Revisions`: its head names a current record with a readable
`status.revisions`), one function decides what a deploy does to each object:
`plan::decide::decide(new, made, live, ledger, reconcile) -> Decided`
(`kix/src/plan/decide.rs`). `kix plan`, `kix deploy`, `kix rollback`, and the
operator's deploy and repair all call it, from the same stored facts: the new
build, the live objects (`inventory::LiveObjects`, one LIST per kind of the
build and of every object the ledger names, and a GET per object for a kind
the account may not list; the operator reads them from its sweep's listing),
and the Kix cluster's records and
revisions (`decide::Ledger`, read from the `Tenancy` the plan already holds,
with the applied hashes of `revision::AppliedHashes`). Live state decides.

For each object of the new build, one rule: skip it when a revision this
Kix cluster needs holds an applied hash for the object with the new build's
object hash, the live object still matches that applied hash
(`AppliedHashes::entry`), and each ceded field that `kix/<cluster>`'s own
entry still owns holds the value the build sends
(`drift::owned_ceded_fields_match`). In every other case apply it, and the
run records the applied hash. When only the third clause fails, the live
object matches an applied hash, so the apply is never drift and never
forced: it is `AppliedByRecord` when a stopped record holds that applied
hash, and `Intended` otherwise. The object hash
(`manifest::hash::object_hash`) is a SHA-256 of the manifest Kix sends
(`sent::of`), and the applied hash (`fieldsv1::applied_content_hash`) covers
the fields this Kix cluster owns except the fields in `kix.run/cede-fields`.
That difference is why the rule has its third clause. Both cover every
other `kix.run/*` annotation Kix sends and leave out the retired notes (`sent::is_retired_note`): `kix.run/identity-hash`,
`kix.run/depends-on`, `kix.run/package`, `kix.run/package-namespace`,
`kix.run/lifecycle`, `kix.run/activations`, and `kix.run/applied-hash`. Kix
sends none of them, and nothing on a live object says which build wrote it.
The revisions say it, by the object's name. So an object whose dependencies
changed and whose own manifest did not is skipped, and so is its revision.

The labels (`decide::Label`):

- `AppliedByRecord(record)`: the live object matches the applied hash a
  revision of that `Failed` or `Partial` record holds. Applied without
  force.
- `LeftByDegraded(record)`: the current `Degraded` record names the object
  and holds no applied hash for it.
- `AppliedHashMissing`: a needed revision names the object with the new
  object hash and holds no applied hash for it. The run writes one
  (`DeployRecord::write_applied`). A missing hash never reads as in sync.
- `Unfinished { record, drift }`: a revision of that `Failed` or `Partial`
  record names the object without an applied hash, and the live object
  matches no applied hash a revision holds. A killed run records no applied
  hashes, so it may have written the object. With a drift report, a revision
  holds an applied hash for the new object hash, and the apply reverts drift
  as below. Without one, the plan document gives the write the reason
  `unfinished_deploy` with the record's name.
- `RevertsDrift(report)`: a revision holds an applied hash for the new
  object hash, and the live object differs from it and from every applied
  hash a revision holds (`drift::check_object`), or it has no Kix field
  records left. The applied hash leaves out the fields the object cedes
  (`kix.run/cede-fields`, `fieldsv1::hashed_projection`), on the apply side
  and the check side, so a ceded field never reads as drift. The manifest
  sent leaves out each ceded field another manager owns
  (`drift::without_ceded_taken`), so a forced apply does not take it back.
- `DriftReported(report)`: a runner that never forces (`decide`'s `forces`
  is false, the operator) and an object whose changed fields another manager
  took from Kix's own `Apply` entry (`drift::conflicts`). It applies the build
  without the fields another manager holds (`drift::without_taken`), so the
  apply is not refused and its own fields are put back, and records no
  applied hash for it (`Decided::unrecorded`, `ops::Recording`), so the
  report stays until the drift is gone.
- `HeldByOtherCluster(report)`: a runner that forces and an object whose
  changed fields another Kix cluster owns. Applied without force
  (`drift::held_by_other_clusters`), so Kubernetes refuses it with
  `ApplyError::KixClusterConflict` instead of the field moving back and forth
  between the two clusters' deploys.

"Kix-owned" fields are those of the cluster's own field manager, or the
legacy `kix` until migration (`FieldManager::counts_as_own`); another Kix
cluster's manager is another manager. A live object that matches an applied
hash some other needed revision holds is no drift and is applied without
force. The Activation record keeps its annotations: no revision names it,
and it is applied when its build hash differs from the new build's.

An import marker (`lifecycle::is_marker`: a `PackageInstance` with
`kix.run/mode: import`, from `kix.mkImport`, `scope.mkCRDRef`,
`mkSecretRef`, or `mkServiceRef`) stands for an object Kix does not make.
Kix writes no object for it. `decide` gives it `ChangeAction::Skip` and
`Label::Unchanged` without reading the cluster, and it is not one of the
objects a build makes. One definition says which objects a build makes on
the cluster: `lifecycle::makes` and `lifecycle::made_by` (with
`StoreGraph::made` over a graph). Everything that compares a build with live
objects or records reads it: the planner's `made` and `listed_ids`, the
operator's `made_by` and its teardown, the offline plan
(`apply::detect_changes`, `Baseline::changes`), the conversion's
`BuildHashes`, `kix diff --live`, and every `kix gc` path (`judge_soft` and
`KeptUpdate` in the default mode, `judge_hard`'s expected set in a full
scan, and `kept_to_rebuild`). So no request names a marker, and gc deletes a
leftover marker as a kept orphan instead of dropping it from the list. The
offline plan does the same (`apply::detect_changes` skips a marker and never
makes one an orphan, and `--reconcile` does not write it). The marker stays a
node of the deploy graph, so an object that needs it still orders after what
the marker needs, and the scheduler checks the marker's target when a node
with a task depends on it (`SchedulerState::is_checked`), or after the last
write (`DeployPlan::checks_build`). The revision lists
it under `imports` (`RevisionImport`: name, namespace, object hash, target,
needs, and the marker's manifest as `hash::hashed_form` gives it), not among
its `objects`, so no reader of `objects` looks for it on the cluster. Without
the deployed build, the old side of a plan or `kix plan --read-only` takes the
deployed markers from `Tenancy::imports_of` through
`owned_view::imports_as_deployed`: an unchanged marker as the new build has
it, a changed one as its revision recorded it. The revision wins over a live
object that an older Kix applied for the marker, because no deploy updates
that object. A changed marker of a format 2
revision, which recorded no manifest, is listed in `unrecorded`, and
`plan::diff_sent` shows it as changed with one difference at `$` whose old
side reads `plan::OLD_NOT_RECORDED` (`ManifestIndex::not_recorded` does the
same for `--detail manifests`). That is the one way a missing old side is
shown. A marker an older Kix applied is named as an object by that
Kix's converted record or a format 1 revision, so it is a candidate like any
object that left the build: kept and listed without `--prune` (it gets the
migration write once, which removes its retired notes), deleted with it, and
never a write or drift.

The run records each applied hash under the object hash of the build's
manifest for the object (`ops::Recording`, by name), because the manifest it
sends can differ from the build's: secret values are filled in, and a ceded
field another manager holds is left out.

The listing gives three answers for an object (`inventory::Live`): present,
absent, or not known. An object of the build whose kind the cluster does not
serve (`Live::Unserved`) is absent, and its apply waits for the kind. An
orphan candidate whose kind is not served is not known: `Decided::unknown`
carries it with the build hash its records give it, and the run's
kept-orphans revision names it again (`KeptOrphans::unknown`). An object the
account may neither list nor get (`Live::Unread`) stops the plan with
`inventory::ReadForbidden`, which names the resources and the verbs. `kix gc`
rewrites the kept-orphans revision without an entry only when the object is
known absent or its delete reported it gone (`KeptBaseline::unknown`). The
kept-orphans revision also names the orphans Kix never prunes
(`ops::Left::never_pruned`), and keeps `whenRemoved: keep` on each object
whose package chose it.

One type decides which orphans no prune deletes:
`kix_core::manifest::lifecycle::KeptWhenRemoved`. `never_pruned(rid)` answers
`Kind` for a Namespace or CRD and `Declared` for an object whose package set
`whenRemoved = "keep"`. The choice reaches it from the build's
`kix.run/when-removed` annotation (a graph note, so never sent and left out of
the object hash) or from `RevisionObject::when_removed`, the revision entry a
deploy writes from that annotation. `Prior::keep` holds it for a deploy and a
plan (from the ledger's revisions and the baseline builds), `kix diff` reads it
from the current record's revisions, and `kix gc` from the kept-orphans
revision and the kept builds. The deploy's prune, the plan's `kept_declared`
prune fate, `PackageDiff::keep_declared`, and `kix gc`'s kept list all ask it.

An orphan is a live, prunable object that the new build does not make and that
the current record's revisions, its kept-orphans revision, or a `Failed` or
`Partial` record's revisions name. An object that a `Degraded` current record
names, and one a `Failed` or `Partial` record names, is taken in only when
the record's revision holds an applied hash for it or it has an `Apply` entry
under the cluster's own manager `kix/<cluster>` (`Ledger::takes_in`), since
that deploy may never have reached it. The legacy `kix` entry alone does not
count, for a `Degraded` record too, because another Kix cluster may have
written the object under it before the upgrade. `Failed` and `Partial` records are left out while
another deploy may be running (`FailedBaseline::left_out`); otherwise the run
supersedes each one it took in (`Ledger::taken_in`). `made` is every object of
the build, so the CRDs and the record the operator leaves out of `new` are not
orphans. Objects another Kix cluster still deploys are kept
(`inventory::split_shared_orphans_listed`, from the listing and the tenancy
the plan already holds).

The plan document carries the labels as `objects.writes[].reason`
(`document::WriteReason`; `Unfinished` shows as `reverts_drift` when it
reverts drift, and as `unfinished_deploy` with the record's name otherwise),
and the text plan counts them. The objects the plan replaces for a fixed field are the document's
top-level `replaces` (`document::Replaced`: `resource`, the changed `fields`,
`owned`, `loses_data`, and `claims_unchanged`), counted in
`packages.summary.replaced`. `Replaced::of_changes` makes them from the
decided actions, and `kix plan --read-only` makes the same list with
`decide::fixed_replaces` from the live objects and the tenancy's revisions.
`kix diff` between two builds makes it with
`apply::fixed_replaces_between_builds` from the older build's
`kix.run/fixed-fields` notes.
`kix deploy` applies with force exactly the objects whose label reverts drift
(`Label::reverts_drift`, `ops::Force::Only`;
`--force-conflicts` still forces every apply), so a revert of drift takes back
the fields others changed and any other conflict still stops the deploy. Each
forced apply goes on only while it takes what the plan's answer from the API
server said it takes (`apply::Takeover::IfTakesBack`). The plan asks
(`CheckedPlan::ask_takes_back`, called first by `CheckedPlan::dry_run`; a
plan made `--offline` and planned again is never asked): for
each forced object it reads the object and sends the manifest the run sends
(SOPS values decrypted, each ceded field another manager holds left out,
`stringData` as `data`, `apply::forced_manifest`) as an unforced dry-run
apply bound to the `resourceVersion` it read (`apply::takes_back`). A forced
apply takes exactly the fields that apply is refused on, so the 409 names
each manager and field, including list elements keyed by a field the server
defaults and a Secret's `data`. Each field's live value is read from the
object (`apply::value_at`, which tries every map key a path with dots could
mean). No refusal is an empty list. A cause whose manager Kix cannot read,
or an empty field path, makes the answer unknown. A 409 that names no manager means the
object moved, and the question is asked again on a fresh read, up to
`TAKEOVER_ATTEMPTS` times. A field that does not resolve on the object, a
refused question, or an object that keeps moving leaves no answer, and the
run applies that object without force, so Kubernetes refuses the conflict.
An answer that names a field another Kix cluster holds (its own manager, or
the legacy `kix` where `FieldManager::counts_as_own` says it is not this
cluster's) leaves no answer too, so Kubernetes refuses the apply
(`ApplyError::KixClusterConflict` for another cluster's own manager,
`ApplyError::Conflict` for `kix`). This catches the fields that
`drift::held_by_other_clusters` cannot find by walking the manifest, such as
a Secret value given in `stringData`.
An object renamed by the migration write in the same run is asked under
`kix` (`FieldManager::legacy_for`), which owns its fields until the write,
as the dry run applies it. The apply asks the same question with the same
function on its own read, under its own manager, and sends the forced apply
with that read's `resourceVersion`, so the check and the write are one step.
A different answer fails with `ApplyError::ChangedSincePlan` and the deploy
stops. A failed read fails with `ApplyError::ReadFailed`, under
`--force-conflicts` too. A 409 on the
forced write means the object moved, and the apply reads and asks again, up
to `TAKEOVER_ATTEMPTS` rounds in all (`ApplyError::KeepsChanging`). A write
to `status` or to any field the answer does not hold does not stop it. A
forced apply (and `--force-conflicts`) leaves out each ceded field another
manager holds on the object it reads, so a ceded field taken after the plan
stays with its manager. The plan hands the run the whole manifest. A replace
applies without force, since Kix deleted the object first, and so does the
apply that follows the wait for an object that was being deleted. The plan's
drift line for a field another manager took names the manager and points at
`ownership.cede`. The operator never forces: it applies an object labelled
`DriftReported` without the fields another manager holds, so its dependents
go on.
`LivePlan::drift_not_reverted` lists them and the operator posts a
`DriftNotReverted` Warning Event for each, which the Event recorder counts on
one Event across requeues. Drift no other manager owns, such as a removed
field or a replicas change Kubernetes recorded no owner for, the operator
applies without force.

`revision::AppliedHashes` indexes the applied hashes of a Kix cluster's
revisions by object name. The planner asks for the entry of an object and
the new object hash (`AppliedHashes::entry`). A reader with no new build,
`kix status`, `kix diff --live`, and the cluster-state fixtures, asks
`AppliedHashes::for_live`: the applied hash the live object matches among
those the revisions hold, so an object a `Failed` deploy wrote reads as in
sync, otherwise the one the current record's revisions hold. An object no
revision names falls back to its `kix.run/applied-hash` annotation when a
record without a map names it, which an older Kix wrote and the migration
write removes. Two revisions that record different hashes leave it not known,
and so does an object no readable revision names while a revision a record
names cannot be read (`AppliedHashes::missing`, warned once). A run
carries the old revisions' hashes into the revisions it replaces even when it
applied nothing, and a revision that exists when the run creates it and that
no record names has its `status.applied` cleared.

Beside `status.applied`, a revision holds `status.fixed` (`Revision::fixed`):
each object hash mapped to the record of the object's fixed fields, from its
manifest's `kix.run/fixed-fields` note (`manifest::fixed::Stored`: the
record's `version`, a hash per field, and `losesData`). It is in
`status` because a revision's name is a hash of its `spec`, so an older Kix
reads the revision as before. `ActivationRecord::create_revisions` writes it
(`Revisions::write_fixed`) at the start of every deploy for each revision of
the build that does not hold exactly the build's records, so the first deploy by this Kix records
it for revisions an older Kix created too. The planner reads it to decide a
replace (see "Fixed fields" below).

The builds stay the source of three things: the old side of the package diff
people review (`Baseline::diff_side`), migration pairs, and `--offline`. The
package diff of a plan compares what a deploy sends (`plan::diff_sent`), so it
lists no "tracking annotation only" resource; `kix diff` between two builds
still does (`plan::diff_graphs`). When the deployed build is not on the
machine, a live object reads as the build's manifest when a revision holds an
applied hash for it with that manifest's object hash, unless it matches what
another deploy applied (`owned_view::kix_owned_manifests_against`). An
import marker has no live object, so the live side takes the build's marker
when the deployed record's package index lists an import with that
marker's object hash (`owned_view::imports_as_built`, for the baseline and
`kix diff --live`), and an import instance does not read as added. A plan
under `--offline` compares the object hashes of the new build and the cached
one (`Baseline::changes`, `apply::detect_changes`, which takes build manifests only and has no identity-hash filter) as a preview. `kix deploy
--offline` plans again from the live cluster once it connects
(`Planner::recheck`) and refuses when that plan writes or deletes other
objects.

`Ledger::of` refuses (`Tenancy::complete_for_own`) when the tenancy could not
read something about this Kix cluster or every Kix cluster, such as the
revision list or the current record's map, so the choice fails closed.

**Fixed fields.** Some fields of built-in kinds cannot change on a live
object, such as a Service's `spec.clusterIP` or a Deployment's
`spec.selector`. The Kix library lists them in `kix/lib/core/kind-facts.nix`
and writes a build-only `kix.run/fixed-fields` note on each object of those
kinds: a `version`, a hash of each field's value, what a replace does to the
pods and claims the object owns (`Owned::None`, `Kept`, or `Deleted`), and
whether deleting the object deletes data it holds
(`manifest::fixed::FixedFields`). The library hashes a value after it drops
the parts Kubernetes reads as absent, and two records are compared only when
their versions match. `apply::changed` is the one place that
decides between applying a changed object in place and replacing it
(`ChangeAction::Replace(manifest, ReplaceReason)`, with
`ReplaceReason::Rerun` for a Job that runs again and
`ReplaceReason::FixedFields(FixedChange)` here). `decide::decide` passes it
`Deployed::Object { rerun_hash, fixed }`, where `Ledger::fixed_on_cluster`
gives the `status.fixed` record of the revision whose applied hash the live
object matches, and nothing otherwise. The object is replaced when the build
records another hash for a field the stored record holds. A field that only
one side records is never a reason to replace. An object with no stored
record, or one that no revision's applied hash matches, is applied in place,
and Kubernetes refuses the apply if a fixed field changed. The engine writes
the applied hashes right after each replace (`scheduler::write_applied` from
`node::replace`), so a run that stops later leaves a record of the new
object and the next plan does not replace it again. A replace loses data
when the stored record or the build's says `losesData` (a
PersistentVolumeClaim, or a StatefulSet whose claims are deleted with it) and
the replace does not keep the owned claims (`FixedFields::changed_from`). It
then becomes a migration pair (`migrate::replaces_losing_data`,
`MigrationPair::replaced`). `migrate::refused(pairs, accepted)` is the one
place that says whether pairs stop a deploy, from a `migrate::Accepted`.
`kix deploy` and `kix rollback` ask it with `Accepted::Shown` under
`--accept-migrations`. `LivePlan::sweep` asks it with
`Accepted::Objects(activation::accepted_replaces(record))` while it deploys
the record, and `Accepted::Nothing` otherwise. `accepted_replaces` reads the
`kix.run/accepted-replaces` annotation, a JSON list of resource ids that
`Records::submit` writes from `migrate::objects_operator_stops_on` of the
plan the person accepted, so the operator replaces with data loss, or takes
back to an older data version, only an object the person was shown. Every path that ends a deploy removes the list
(`record_finish`, `fail_deploy`, `fail_queued`, `end_partial`, and
`fail_attempt` when it gives up). A sweep
that finds another replace losing data, or another object whose data version
goes back, returns `LivePlanError::DataLoss`. A repair, which is also how the
operator restores the current record after a newer deploy failed, never does
either.

`cluster/data_version.rs` compares the `kix.run/data-version` annotation
(`keys::DATA_VERSION`, the `dataVersion` argument of the library's builders)
of two versions of an object. `decide::decide` compares the build with the
live object (`Decided::older_data`), because a revision holds no annotations,
and because after a deploy that failed part-way the live object already has
the newer version while the current record names the older one. An offline
plan and `kix diff` between builds compare manifests
(`migrate::builds_going_back`). Each object that goes back is a
`MigrationPair` with `older_data`, so `migrate::refused` decides on it too.
There is no stop when either side has no version, or one that does not parse.

`PackageDiff::set_data_version_changes` (`plan/data_versions.rs`) fills the
warning beside it, `data_version_changes` in the plan document: modified
objects whose version rises, and modified objects with a version on one side
only when more than their metadata changes. `Planner::check` compares with the
live object, and an offline plan and `kix diff` with the old manifests. It
never stops a run. `plan::render_data_version_changes` prints it with the
package diff, so every view has it.

A
create that Kubernetes refuses after the delete is `ReplaceError::Create`,
whose text says the old object was deleted and is not on the cluster.

### Migration to revisions

Each record is read from its own source (`tenancy::Tenancy`): a record with a
readable revision map from its revisions, whatever its Kix cluster's head
names, and a record without one, which an older Kix wrote, from the objects'
`kix.run/activations` note, its `status.packageIndex`, and its
`status.orphansKeptFrom`. `Tenancy::source_of` only says which record a
reader shows as current: the one the head names, unless it is `Superseded`
or gone, or another record without a map is current by phase while the head's
record still has a current phase (`tenancy::older_kix_deployed_after`;
`head::take` rebuilds the head from the phases in the same cases).

**Conversion first** (`revision::convert`). Before a run writes any object,
under the lock, `DeployRecord::begin` gives every record a later run needs
and that has no map revisions: the record `convert::current_of` picks (the
head's, else the newest by phase) and each `Failed` or `Partial` record
(`convert::targets`). What a record names comes from its package index with
names, else from the live objects carrying the hashes the index lists, else
from the live objects whose note lists it; revisions are split by package
instance and refused past the size limit. An object the index does not
place goes in the instance its `kix.run/package` and
`kix.run/package-namespace` notes name (an instance's own PackageInstance,
stamped `_cluster`, in its own instance, by `store_graph::instance_of_record`),
and one with no package note or stamped `_cluster` in the cluster level
(`Live::noted_instance`). A record without an index whose cluster level is
too large gets its own advice. When a record
needs the listing (no index, an index without names, or a kept build without
a map) and the listing missed a kind (`inventory::Listed::forbidden`),
`convert::plan` refuses with `Refusal::NotListed` (`[K9558]`), in the run
and in the plan alike, because a conversion written from a partial listing
would forget those objects for good. An object's
`kix.run/applied-hash` goes into the status of the revision that names it
only when the live object carries the build hash the revision gives it and
its `kix.run/activations` note lists the record (`convert::noted_applied`),
because another Kix cluster that builds the same file stamps the same build
hash. A record without a hash gets no applied hashes. Each object's `needs` come from its live object's
`kix.run/depends-on` note, each hash named by the live object that carries
it (an edge to an object that no longer carries the hash is lost), and an
instance's lifecycle from its live objects' `kix.run/lifecycle` note
(`convert::Live::with_noted_needs`, `lifecycle_of`), because an older Kix
recorded them nowhere else. The current record also gets a kept-orphans revision
from the builds its `status.orphansKeptFrom` lists (a build that is a record
with a map is read from its revisions, which `keep::needed` keeps; any other
from the live objects whose note names it, as the older Kix found them). Then one
write per record names the map (`Records::name_revisions`), the current
record last. The conversion runs in a deploy, a rollback, the operator's
deploy, and its repair alike, and before the run's own revisions are created
so a revision both share is named before it could be cleared as unnamed. It
is safe to run twice (content-named revisions, merged applied hashes, a
record with a map is not converted again) and to stop between any two
writes (it changes no object, so the notes stay for the next one). A plan
(`planner::ledger_for`, `LivePlan::sweep`) computes the same conversion from
a listing of every labelled object and reads the records through
`Tenancy::with_conversion`, so `decide::Ledger::of` always reads revisions.
The builds Kix reads a lost revision from (missing, or unreadable but not
`Newer`) are the builds at hand. `tenancy::read` adds the build of each
record naming a lost revision that this machine holds
(`Tenancy::with_local_builds`, through `baseline::record_graph`), so every
reader (deploy, rollback, plan, gc, status, the operator) sees them. A
command adds its own build with `Tenancy::with_rebuilt`: `ledger_for` after
the conversion, `Baseline::of_cluster` and `of_live`, `LivePlan::sweep`
(the record's `RevisionSet`, repair or deploy), and `kix gc --full-scan`
(`inventory::sweep_managed_with`, the build it compares with). A revision is
named by a hash of its `spec`, so a lost revision whose name one of those
builds gives reads as that build's copy, with no applied hashes, and its
objects are applied again. Such revisions are left out of
`own_listed_revisions`, so the conversion sees only what the cluster holds.
A deploy's `Revisions::create` recreates those of its own build; an
operator repair, which writes no record, creates those of its record's
build (`LivePlan::rebuilt`). A lost revision no build at hand names still
refuses, and the message names the record whose build to deploy (worded
for a current or an unfinished record).
`AppliedHashes` reads a note's applied hash only for an object whose note
names a consulted record without a map.

**The migration write** (`migration_write`) then only tidies metadata.
`migration_write::needed` decides, every deploy, whether an object needs
it: it carries either note that is not kept for an older Kix, a key of a
retired domain, an `Update` entry under `kix` that is not kept, or an
`Apply` entry under `kix` the cluster takes (`takes_legacy`: a record of the
cluster names the object, no other Kix cluster without a map is in its
note, and every other Kix cluster whose records name it has its own
`Apply` entry). The write is one JSON patch: `test` on `resourceVersion`,
move the `Apply` entry under `kix` to `kix/<cluster>` (or remove it when the
cluster's own entry exists), remove the `Update` entries under `kix`,
remove both notes and every retired key. `migration_write::write` builds it
from the object as just read, judges which Kix clusters name the object with
the prune guard's tenancy (`PruneGuard::tenancy_naming`, read again when the
object names a record it does not settle), and builds it again only when a
422 refusal comes from an object that changed since the read, up to five
times; any other refusal is reported as itself. The planner lists the
objects (`Decided::migrations`, `renamed`, `orphan_migrations`) and judges
drift as the write leaves it: the `kix` entry counts as the cluster's own
only where `takes_legacy` holds. Any other object it applies, which adds the
cluster's own entry. The plan document counts the writes in
`metadataRewrites`, and `Work::Changes` holds while any is left or a record
needs converting. The run writes it in `KubeResources::apply_as` before an
object's first apply (for an object the plan forces, asking the API server
what the forced apply takes from the object it reads, as the forced apply
does, under `kix` while the write renames that entry
(`migration_write::applies_as`), and testing that read's version), and
after the nodes to each unchanged object and each kept orphan
(`Run::migrate_unchanged`, best-effort). A dry run applies a renamed object
under `kix`, which owns the fields `kix/<cluster>` will own.

While an object's note names a record of another Kix cluster that has no
map and is not `Superseded`, or a build such a record kept
(`Tenancy::older_kix_hashes`), the write keeps both notes, writes the
deploying record's hash into the first beside that cluster's hashes, and
leaves the entries under `kix`; the apply adds the cluster's own entry
without force (`Label::HeldByOtherCluster`, `WriteReason::HeldByOtherCluster`,
because `drift::held_by_other_clusters` counts `kix` as another Kix
cluster). The operator applies such an object too, and any object on which
the Kix cluster has no `Apply` entry of its own: it reports drift instead
only when another manager took a field from that entry. A changed value on
such an object is refused with a conflict that names `kix`. The same test, evaluated each deploy, finishes the job once
that cluster has revisions.

**Releases** happen in the prune step (`Run::release_shared`,
`ResourceIo::release`): for each orphan another Kix cluster still deploys,
an empty apply under the cluster's own manager when the object has an
`Apply` entry under it; the entry under `kix` is never touched. The plan
lists in `migrations.releases` only the shared orphans that carry the
cluster's own entry (`inventory::releases_of`). `KubeResources::release`
judges the object the apply returns, and fails when the entry is still
there or when discovery does not list the kind. A release that fails leaves
the object in `left`, so the kept-orphans revision names it and the next
deploy tries again. The record stops naming a shared orphan only once the
run saw its entry gone. A plan whose only work is a release is
`Work::Changes`, and a run whose only change was a release finalizes
(`Run::released`). Under `--skip-orphan-check` nothing is released, and the
shared orphans go to `left` the same way.

**Applied hashes before finalize.** After the nodes, `Run::record_applied`
writes the hashes of what the run applied and carries earlier hashes into
the run's revisions (`ActivationRecord::replaced` pairs each new revision
with the revisions of the current record's map as `begin` found it, before
`begin_deploy` replaced it, and with every other kept revision, such as a
failed deploy's; old revisions that disagree on an object carry no hash). A failure stops
the run with `DeployError::AppliedNotRecorded` before it tidies notes or
finalizes: the record is marked stopped, the previous record stays current
with its revisions, and the objects without a hash are applied again by the
next deploy.

**An operator older than this Kix.** Before planning, and again in
`kix-cli`'s `lock::take`, a command that changes a Kix cluster refuses when
a record of it that is current, queued, or deploying is operator-driven and
the Activation CRD does not list `revisions`
(`activation::features::operator_without_revisions`, `[K9557]`). Kix cannot
tell such an operator from an uninstalled one, so `kix deploy
--operator-removed` (`PlanFlags::operator_removed`, recorded in a saved plan)
states that none runs: before the deploy plans, `Planner::take_back` takes the
deploy lock (with the build's record, as `settle_lock` does next, so a dead
run of the same build is continued) and `features::take_back` marks each
queued record the operator drives `Superseded`, each one it was deploying
`Failed`, and removes `spec.source` from those and from the current record, so
no record is refused any more and later commands need no flag
(`PlanEvent::TookBack`, which also prints a `kubectl` command to look for
operator pods, since Kix cannot tell whether one still runs). A flag that
finds nothing to take back says so (`PlanEvent::NothingToTakeBack`). `kix
plan` records the flag and writes nothing, and refuses `--out` with it,
because the deploy of a saved plan would take the cluster back first and then
refuse the plan for its lock generation. `--operator` commands keep
`require_features`.

`kix gc --full-scan` rebuilds a kept-orphans list whose revision is missing
or cannot be read (`Tenancy::only_kept_unreadable`): it names every labelled
object the cluster applied (an `Apply` entry under its manager, or one under
`kix` with a note naming a record of the cluster) that no other revision of
the cluster names and that the build compared with lacks
(`revision::keep::kept_to_rebuild`), and writes it under a lock bound to the generation
read before the scan (`gc::write_rebuilt`, `revision::keep::rebuild_kept`),
then scans again. Nothing says which build wanted each object, so the list
names each with the hash `revision::REBUILT`, which no object hash equals,
and with no edges.

`kix gc --full-scan` judges by name (`gc::plan::judge_hard`): an object the
build compared with makes is never garbage, whatever annotations it carries,
and one it does not make is garbage (`GarbageReason::NotInBuild`) unless a
record that may still be deploying names it, another Kix cluster deploys it,
or, for a Kix cluster read from revisions, a revision other than the
kept-orphans one names it. It names the package of a garbage object from
the instance the kept-orphans revision records for it
(`Tenancy::kept_instance_of`), or from the `kix.run/package` note an older
Kix stamped. A deploy fills that instance in `ops::kept_orphans_revision`
from `Prior::instances` (`edges::instances_of`: the instance revisions of
the records the ledger reads, then what an earlier kept-orphans revision
recorded), and an entry without one names no package. The default mode deletes the kept orphans whose
kind, namespace, and name the Active build does not make
(`gc::plan::kept_garbage`). An object no record of any Kix cluster names
that carries the cluster's own `Apply` entry is attributed to it
(`inventory::attribute`, `Tenancy::holds_own_entry`), so a full scan judges
it without `--include unattributed`.

The package diff's old side is the Active build when this machine has it
(`Baseline::diff_side`). Otherwise it is synthesized from the baseline's
manifests, and each object goes to the package that the Active record's
package index places it in (from its revisions, by name, or from
`status.packageIndex` by the identity hash an older Kix stamped), then a
folded-in Failed record's, and only then to where the new build puts that
identity (`StoreGraph::synthesize_placed`). The build
on disk wins over its record's index; when both are present and differ, the
plan logs a debug note and uses the build. A record without a readable index
(Kix 0.5 wrote none, and neither does the operator for an Activation applied by hand or from git) gives the new-build placement, so an object that moved
between packages and changed shows only under its new package.

`kix/src/plan/baseline.rs` does the resolution and owns two refusals: a
record whose closure is not in this machine's store is reported and
deliberately *not* consumed (it keeps asking until someone handles it), and
a non-operator `Deploying` record means another deploy may be in flight, so
the failed closures are left out of the plan and the `kubectl patch` escape
hatch is printed, rather than guessed at. It prints nothing itself: each
finding is a `PlanEvent`, and `kix-cli`'s `plan/progress.rs` prints it, the
unusable-build warnings even under `--quiet`.

One thing the record's new timing changes visibly: it is created before the
first wave, so the plan's last-wave apply of it reports `configured`, not
`created`, and a deploy summary's counts shift by one. Doc captures that show
a record line need regenerating.

- `commands/deploy/` (`mod.rs`, `observer.rs`, `saved_plan.rs`): deploy pipeline: plans through `plan::prepare` and `kix::plan::Planner`, which resolves the old activation (if its store path is gone, GC'd or built elsewhere, `Baseline::of_cluster` rebuilds the old manifest set from the live Kix-managed resources that name the Active record, a Failed record of this cluster, or a build under `orphansKeptFrom` (`inventory::SweepScope::Records`), so another Kix cluster's objects never become orphans, as their Kix-owned view against the new build (`owned_view::kix_owned_manifests_against`), excluding Activation CRs, so change detection and prune ordering still work; the same sweep, grouped by the other builds each object names (`baseline::LiveClosures`), resolves the Failed records and `orphansKeptFrom` sources this machine has no build for, so they are consumed and shortened like locally built ones instead of carried forward with a warning each (`PlanEvent::FailedUnresolved` carries every unresolved record at once, printed as one block); this rebuild feeds only the package diff, since the one planner decides from the live objects and the ledger; `StoreGraph::synthesize` then rebuilds a package-level StoreGraph from the stamped `kix.run/package` annotations + live PackageInstance versions so the plan shows changed/unchanged packages, not everything "added". Same two functions `kix plan --read-only` and `kix diff` use for the live and snapshot sides), displays plan (`prepare` is `kix plan`'s; when connected and there is something to write, the plan is the server-side dry run of `commands/plan.rs`, and a plan with refused writes stops the deploy before it applies anything under `--on-error stop`), confirms, and runs the engine through `CheckedPlan::run`. **One path before and through the run, shared with rollback** (`mod.rs`): `Command::{Deploy, Rollback}` names the command for the prompt, the stop advice, and the summary (`observer::closing`, `summary_line`), and `RunOptions` holds the run settings. `preview`, `refused`, `confirm`, and `run_planned` are the steps both commands call in order once they have a `Planned`. `start(client, &CheckedPlan, &LastRuns) -> bool` wraps `CheckedPlan::start` and is the one place `kix deploy` (online before confirmation, `--offline` once it connects) and `kix rollback` decide whether to run; with nothing to do it says how many failed records it marked Superseded and the caller prints its own "nothing" line, and when only Jobs remain it says why the run still starts. `run_plan` runs `CheckedPlan::run` for both, forwarding SIGINT/SIGTERM to the cancel token, syncing the kept-orphan roots, and returning `RunEnd`. `commands/plan.rs` holds `scheduler_config(timeout, on_error, names_flags)`, the engine settings `kix plan`, `kix deploy`, and `kix rollback` share, `dry_run_of(&CheckedPlan, client, sops, names_flags)`, the async dry run (with the observer that records nodes that failed with no answer and nodes never tried), and `fill_checks`, which fills a plan document's conflicts, refused writes, objects not checked, and prune from the dry run. `admission_reason` maps each `Refusal` to its `RefusalReason`, so an unreachable webhook is `RefusalReason::WebhookUnreachable`, set where the refusal is classified. Observer selection: `--log-format tui` (+ interactive stdout) uses `graph_stream::GraphStreamDriver` for the inline tree dashboard; otherwise a line-oriented `StreamCliObserver` (`observer.rs`) prints one line per terminal `Verdict`. `--reconcile` forces re-apply of all resources even when activation identity matches (heals drift). `--dry-run` runs `kix plan` with the same flags (`DeployArgs::plan` is the shared `PlanArgs`). **Exit status and local cache**: `RunEnd::of` reads the engine's result, which is `Ok` with `failed > 0` under `--on-error continue` and after a failed prune delete under either policy. `succeeded` (no failed and no cancelled node) decides the exit status, so any failure exits 1; `current` (no `Err`, no cancelled node, so the engine finalized rather than aborted) decides whether `save_activation_path` caches the build. Rollback uses the same `RunEnd`. A successful run ends with one `Deploy complete` line (`observer::summary_line`). Any other run ends with `observer::closing`: the counts (held-back objects as `not finished`), the failed resources from `DeployResult::failures`, which deployment record is Failed and which stays Active, and the next command; an interrupted run names the cancel reason. The text renderers skip a `DeployEvent::Stopped` whose reason starts with `stream::HALTED_ON_FAILURE`, since the failed node's own line already carries that message; the JSON log keeps it. `--operator` delegates to `kix-operator` instead; `operator::watch_activation_progress` returns `Reconciled::{Active, Degraded}` and a Degraded record exits 1 after the cache is saved. `--force-conflicts` opts in to SSA force (default off: conflicts surface as `ApplyError::Conflict` with the conflicting field paths and current owner; use this when migrating a resource away from kubectl/helm for the first time). Import markers (PackageInstance with `kix.run/mode: import`) are applied like any other resource: their readiness check in `readiness::wait_for_import_target` polls the cluster for the described kind/name, so imports whose installer is in the same deploy are naturally wave-ordered after it. **Topology label preflight**: after the plan and before the confirmation, when a cluster connection already exists (not under `--offline`), `topology::topology_keys` reads every `topologyKey` the new manifests' spread constraints and (anti-)affinity name, `topology::list_nodes` lists the nodes once, and `topology::assess` prints one `warn:` line per label that a schedulable node lacks under a `DoNotSchedule` rule (the compiler derives spread on `cluster.topology.zoneKey` and cannot see a node; without this the first sign was a readiness stall naming the Deployment and nothing else). From the same node list, `topology::assess_replica_fit` prints one `warn:` line per Deployment or StatefulSet with an integer `spec.replicas` above `maxSkew` times the distinct values of a `DoNotSchedule` key among the nodes it can use. Then `report_shared_domains` lists the running pods of the namespaces whose workloads carry a `DoNotSchedule` spread (`topology::shared_domain_namespaces`, `topology::list_live_pods`) and prints one `warn:` line per `topology::SharedDomain`: a node or zone that already holds more of a workload's pods than `maxSkew` while one of them keeps data on its node, which would stop the rollout. A 403 on nodes or pods is a `note:`, not a failure, and a 403 on PersistentVolumeClaims or PersistentVolumes checks `hostPath` volumes only and says so. It warns only and never refuses, with one exception: before all of these, `single_node_refused` stops the deploy with `[K0073]` (`topology::single_node_refusal`) when the build's index says `multiNodeUnset` (`StoreGraph::multi_node_unset`, written when the definition leaves `cluster.capabilities.multiNode` unset) and the cluster has exactly one node without a `NoSchedule`/`NoExecute` taint outside `node.kubernetes.io/` (a cordon still counts), naming `cluster.capabilities.multiNode = false;` as the fix. It runs even under `--quiet`; a 403 on nodes is a note. A workload without `spec.replicas` is fitted at the maximum of the autoscaler in the build whose `spec.scaleTargetRef` names it (`autoscaler_max`).
- `commands/deploy_log.rs`: non-interactive deploy observers for `--log-format={line,json}`. `LineObserver` emits exactly two events per resource: one on `Verdict::Running + NodeDetail::Applied` ("created"/"configured") and one on terminal `Verdict::Ready` ("ready"). Intermediate `ReadinessProgress` events are suppressed unconditionally: the log is a resource-granular activity stream, not a live dashboard. What it does print for a long wait is the watchdog's `DeployEvent::Waiting` (one `waiting>` line per node at 10s, 30s, 60s, 120s, then every 60s, with the last readiness message and the readiness budget), so a wait on an absent import target is visible before its timeout; `StreamCliObserver` prints the same line dimmed. `JsonObserver` emits NDJSON with the same suppression rule, one `kix::cluster::deploy_log::Line` per event: every object carries `type`, `elapsed_ms`, and `schema_version`, a date set like the plan's. The JSON Schema of `Line` is committed at `kix-cli/schema/deploy-log.schema.json` and checked by the same `schemas` test as the plan's, and `tests/fixtures/deploy-log.ndjson` holds the exact lines of every kind of event. After the run `deploy` calls `JsonObserver::summary`, which prints a `summary` object (`dry_run`, `succeeded`, the six counts, and `nothing_to_apply`) in place of the text summary line. A deploy that stops because nothing needs applying (`say_nothing_to_apply`, or `prepare` finding an empty build) calls `JsonObserver::nothing_to_apply` instead, so the log still ends with a `summary`, with `nothing_to_apply: true` and `unchanged` from `plan::Start::Nothing { unchanged }` (every node of the plan, which a run would report unchanged; the human line prints the same number). A prune delete that found nothing to delete (`Pruned::Gone`, `Pruned::NotServed`) ends with `NodeDetail::AlreadyGone`, whose text is `Pruned::already_gone()`; `delete_line` prints it in place of "deleted", the JSON log carries it as `already_gone`, and `kix gc` prints the same text. Under `json` stdout holds only the log: `main` marks it as a document, so the plan and other text before the run go to stderr. `pretty` (the default) is the colored `StreamCliObserver` on TTY stdout and automatically downgrades to `line` on non-TTY. `-v` only expands Unchanged/Skip/Cancelled lines; it never turns on readiness-progress chatter.
- `commands/graph_stream.rs`: inline graph-streaming dashboard. `GraphStreamObserver` implements `DeployObserver` as a cheap mpsc sender; a dedicated OS thread owns a ratatui `Terminal` with an `Inline` viewport (default 3/4 of the screen, override with `KIX_TUI_HEIGHT`), receives `DeployEvent`s + periodic ticks, updates `ViewState`, and redraws the tree. A dimmed `─` rule pinned to the top row of the inline viewport separates scrollback history (above) from the live dashboard (below). Nom-style viewport: every Ready resource is flushed to scrollback the tick it completes; the live viewport only ever contains Running / Failed / AwaitingInput / Drift rows plus a collapsed `N packages pending` summary for work that hasn't started. When all members of a package are flushed, a single package-summary line is emitted to scrollback so history reads as a progressive collapse. Failure frame pins a `⚠ failures` block at the top. Active-resource rows carry the latest readiness-progress message (`⏵ Deployment/foo  ⏱ 12s  2/3 ready`) from `NodeDetail::ReadinessProgress`. On spawn the driver redirects the tracing subscriber to `/tmp/kix-tui-<pid>.log` via `crate::trace_sink`; without that, `-v` under `--log-format tui` would tear the ratatui backing buffer with stderr writes. `Ctrl-C` / `Esc` in the viewport cancels the underlying `CancelToken`.
- `trace_sink.rs`: runtime-switchable tracing writer. Default target is stderr; `GraphStreamDriver` flips it to a per-PID log file for the lifetime of the TUI session via `redirect_to_file()` / `restore_stderr()`. The single MakeWriter entry point `trace_sink::make_writer` is wired into `tracing_subscriber::fmt` in `main.rs`.
- `cluster/scheduler/` prune: an orphan whose kind is `Namespace` or `CustomResourceDefinition` is reported and never deleted (`lifecycle::never_pruned`, shared with `kix gc` in soft and hard mode and with the operator's teardown when an active Activation is deleted). Both take far more with them than the object named (a Namespace takes every object inside it, and a CRD takes every custom resource of that kind on the whole apiserver, including ones no Kix cluster ever touched), and neither is dangerous to leave behind, so removing one is a deliberate human act.
- `cluster/apply/` `ApplyError::CrdStoredVersion`: the apiserver refuses a CRD that drops an API version the cluster still has objects stored at, reporting it as a validation error on `status.storedVersions` that says nothing about what to do. `classify_apply_error` turns it into an error naming the fix: migrate the stored objects to a version the CRD still serves, or keep serving the old one. A deploy meets it whenever a vendored CRD is re-vendored after upstream retires a version.

- `commands/diff.rs`: one comparison of two `StoreGraph`s (`compare`, which `commands/plan.rs`'s `run_read_only` calls for `kix plan --read-only` with the live cluster as the old side), rendered by the same `plan::*` producers the deploy plan uses (text, `json`, `yaml`, and `markdown` for PR comments) plus stateful migration pairs. `--detail plain|fields|manifests` (default `plain`) sets how much `json` and `yaml` say about each change; text and markdown ignore it. New side: the flake's build, or `--bundle <file>` read through `kix_bundle::read_build` (content and cluster name checked, as for `kix plan --bundle`). Old side: `--from-bundle <file>` is a bundled build, read the same way; `--from <dir>` is a build result when `kix-packages.json` is inside, otherwise a manifest directory. A directory holding `kix-snapshot.json` (`cluster::snapshot::Snapshot`, written by `kix snapshot`) is the live comparison run against saved state: `snapshot_side` rebuilds the `Tenancy` from the saved heads, records, and revisions (`Tenancy::of_saved`, the same `from_state` the live read uses) and the objects as `Observed` (served form plus the applied hash computed before `Secret` values were redacted), and hands them to `live_side`, the same function the live path uses after its sweep (`read_live`); only API discovery (`namespaceless`) and `left_behind` are skipped, and `kubernetes` is null. A directory without that file (a snapshot by an older Kix, `kix export`) is synthesized from its YAML (`StoreGraph::synthesize`) and compared as the live cluster is (`diff_sent`: what a deploy sends, joined by kind, namespace, and name, placed by the new build); `kix.run/identity-hash`, when present, reuses the build's store path for an unchanged object, and without it Secret values and server normalisation show as changes; `--bundle` with neither compares against an empty build, so everything is added and the cluster is not read; otherwise it is the live cluster's objects of the built Kix cluster (`SweepScope::Cluster`, less the objects the build drops that another Kix cluster's current build still contains, which deploy would keep), fetched as the **Kix-owned view** (`owned_view::kix_owned_manifests_of`) and synthesized the same way. Each object is read once into `owned_view::Observed`, which carries its applied hash (`fieldsv1::applied_content_hash`); the replace-by-build-manifest step, `drift::check_observed`, and `AppliedHashes::for_observed` read that hash instead of recomputing it, so a snapshot whose Secret values are redacted judges each object as the live read would. A live object is replaced by the build manifest of the same kind, namespace, and name when a revision of the Kix cluster holds an applied hash for it with that manifest's object hash, unless the live object matches an applied hash another deploy recorded: Kix applied that manifest to it, so the build does not change the object, and no server normalisation (an `omitempty` `""` dropped, a field another manager took, `creationTimestamp: null` in an atomic list, a webhook default, a CRD-pruned field) reaches the diff. Whether the object was edited since apply is drift, reported separately. A field the server refused or changed at apply (a field the CRD schema pruned, a value a mutating webhook overwrote) does not show here, because the object compares as its build manifest and the drift stamp is taken from the apply response. `kix plan` reports it in `not_kept` before the write, and `kix deploy` warns about it after the write (`cluster::kept`). Every object not swapped goes through `redact_secret` against the build manifest of the same name: each `data` key in a Secret's view becomes the build's `data` or `stringData` value when the decoded live value equals it, otherwise `LIVE_VALUE_NOT_SHOWN`, and each `stringData` key the build declares and Kix's fieldset lists is restored the same way. No live Secret value reaches the comparison, whether Kix applied the Secret through `data`, through `stringData`, or not at all (no Kix `Apply` entry, so the view is the whole object). A SOPS Secret, whose build has no plaintext, compares on its other fields only, so a value changed out of band does not show. `kix_owned_view` itself (snapshot, deploy plan) runs `redact_secret` with no build, so every Secret value in it is `LIVE_VALUE_NOT_SHOWN`. Only the current record (`activation::keep_current_record`: Active or Degraded, newest `deployed-at`) is kept, by the live comparison and by `kix snapshot`, so the summary's old activation is the one the cluster runs. A Job Kix built never deletes itself (the library refuses `ttlSecondsAfterFinished` on a Job and `helm.nix` strips it from chart Jobs), so a finished Job is on the cluster and compares like any other object until a later build drops it. `StoreGraph::synthesize_placed` places a live object first by the deployed record's package index (`status.packageIndex`, see `activation/`): when the index lists the object's `kix.run/identity-hash`, the object goes where the deployed build put it, so an object that moved between packages and changed shows removed from its old package and added to its new one, as with the deployed build on disk. `kix diff` reads the current record's index; a plan reads the Active record's, then the folded-in Failed records', newest first (`Baseline::synthesized`). Kept builds name no record, so their objects are not placed by an index. Without an index (a record written by Kix 0.5, one too large to store, an unknown `format`) or for an object the index does not list, `StoreGraph::synthesize` places a live object by its kind, namespace, and name in the new build, and a moved object shows only under its new package: under every build package that lists that identity (the index of a build made by Kix 0.6.0 or earlier can list an import marker such as `secret-ref-*` under several; a newer build lists every path under one package, so the first comparison against a 0.6.0 record shows such a marker as removed from the package that no longer lists it, although nothing is deleted), as a build package's own PackageInstance, or at cluster level. The `kix.run/package` stamp is read only for an identity the build does not have, because a build stamps every PackageInstance, import markers included, `_cluster`, and a marker several packages hold with the package that built it. So a marker whose identity hash moved after a failed deploy still sits under its declaring package as a changed resource, not as a removed package. For an unknown identity, an import marker stamped with a package joins it, and any other PackageInstance (a `kix.mkImport` platform import such as `platform-storage` is stamped `_cluster`) is a package of its own. `PackageDiff` carries `cluster_level` (resources outside any package: Namespaces, CRDs, and cluster-scoped bundles) and `activation` (old → new record name) so nothing the old flat comparison showed is lost. Against the live cluster, `LiveSide::set_aside_left_earlier` records every stamped, prunable live object the build lacks as an orphan, and takes out of the old side the ones the current record's package index does not list either: an earlier deploy left those, so the build does not remove them. Only then does `LiveSide::old_graph` add the import markers that index lists (`owned_view::imports_as_built`), so an import is never an orphan, against the live cluster or a snapshot. The document lists every orphan under `prune` with the fate a deploy with no flags gives it (`commands/plan.rs`'s `prune_entry`, which `kix plan` uses too), and the text output lists them as `kix plan` does. An orphan whose manifest is an import marker (`kix::plan::import_markers`, `lifecycle::is_marker`; `CheckedPlan::orphan_markers` for a deploy plan, which judges each orphan by its live object first and by an earlier build's manifest only when the plan read no live object) sets `PruneEntry::import_marker`, and `plan::render_plan_orphans` counts those on one line after the other orphans. An orphan that holds data or may hold data (`migrate::holding_data`, which applies `migrate::data_held`, the rule behind the migration pairing's `may_hold_data`, to the orphan's earlier-build manifest or live object; `CheckedPlan::orphans_holding_data` for a deploy plan) sets `PruneEntry::holds_data`. `data_held` answers `DataHeld::Yes` for a `kix.run/holds-data: "true"` mark or an unmarked object that declares storage, and `DataHeld::NotDeclared` for any other custom resource with no mark, which also sets `PruneEntry::holds_data_not_declared`. An orphan with no manifest at all is `DataHeld::NotRead`, which also sets `holds_data_not_declared`. Every orphan's entry also carries `PruneEntry::data` (`DataJudgement::of`): the answer (`yes`, `no`, `not_known`), why, and the outcome `migrate::data_outcome` gives from the claim's bound volume (`DeleteWait::volume`, which `read_prune_volumes` in `plan/planner.rs` reads after the dry run, by reclaim policy) or else from the `losesData` of the manifest's `kix.run/fixed-fields` record (`migrate::judge_deletes`, `CheckedPlan::orphan_data`). `Plan::deletes_data` lists the deleted entries (`PruneEntry::deleted`: fate `delete` or `delete_not_checked`, the latter for an orphan the dry run gave no answer) whose data goes or may go with them. `plan::render::render_data_loss` prints them before everything else in the text plan (`commands/plan.rs`'s `print_text`, and the operator path of `kix deploy`), `render_data_loss_markdown` after the Markdown heading, and `data_loss_reminder` right before `deploy::confirm` asks, `--yes` included. `Plan::count_deleted_with_data` sets `packages.summary.deleted_with_data`. At run time, the scheduler's `PruneStart` event carries `deletes_data` (`migrate::judge_deletes` over `Prior::manifests`, kept by `Judged::deletes_data`), which the CLI observers print as `This deploy deletes data:` and the operator logs as a warning and puts in its `PruneStart` Event note. `plan::holds_data_note` ends the object's line with `(holds data)`, `(may hold data: not declared)`, or `(may hold data: not read)`, in `render_plan_orphans` (which counts each on the count line), the plan's prune waits, and both `kix gc` delete lists. It lists them one by one for `kix plan`, for a run that deletes them (`PrunePolicy::Delete`), and under `-v`. The exit status is `Plan::has_changes`, the same question `kix plan` asks. Exit 2 on any difference. It prints the `Plan` document for `-o json|yaml` (`made_by: builds` for `--from <build>`, `--from-bundle`, and `--bundle` alone, `live_read` otherwise; the write-path checks are `not_checked`). Against the live cluster it runs `drift::check_object` on every compared object and fills the `drift` section from the drifted ones (`origin::live_drift`), with or without the deployed build; the deployed value of a field comes from the build manifest when the identity hash is unchanged, else from the deployed build if loaded. When it can load the deployed build (`deployed_build`: the new build when the current record names it, else the record's `kix.run/built-via` directory) it also labels every field change three ways with `origin::label_live`, keeping each compared object's served form for the `managedFields` that name who made a drift; a drift on an object whose identity hash did not change is `drift_kept`. The text and Markdown output end with the drift section, printed after "No differences found." too, and a line saying what a read-only comparison cannot see. Drift alone does not make the exit status 2.
- `commands/plan.rs`: `kix plan`: `prepare` (the build, then `kix::plan::Planner` with the command line's flags or a saved plan's, against `OldSide::LocalCache` under `--offline` and the cluster otherwise), then `dry_run` (the engine under dry run with a `DryRunObserver` that counts writes on a stderr progress line and records failed and never-tried nodes), then `document` (the overlay, refusal classification, prune fates from the journal's prune answers, and `not_checked`). `print_text` is the plan text `kix deploy` also prints before confirming; `kix plan` passes `verbose` so every resource and field shows.
- `commands/gc/` (`mod.rs`, `plan.rs`, `render.rs`): soft (the objects the Active record's kept-orphans revision names, or the closures under its `status.orphansKeptFrom` for a Kix cluster not read from revisions (`Tenancy::kept`), minus the Active build; afterwards it names a kept-orphans revision of what remains, keeping entries whose kind it could not read) and hard (full cluster scan against the Active build; for a Kix cluster read from revisions, an object a revision names is garbage only when the kept-orphans revision alone names it, `Tenancy::gc_may_delete`; a missing or unreadable kept-orphans revision is rebuilt first, see "Migration to revisions") garbage collection. Both keep everything the Active record's build contains, so gc never undoes a rollback or deletes what files not yet deployed drop. `active_build` reads that build from the cache or Kix's local store, and otherwise builds the current files and uses them only when their identity hash is the record's (`check_files_build`, which refuses otherwise, naming a Partial record of the files' build). Neither mode deletes an object a pending record names (`Tenancy::pending_records_of`): a full scan returns them as `Judged::held` from `judge_hard`, and soft mode splits them out with `kix::plan::keep_held` (`inventory::split_held_live`, one GET per candidate); both print them under "Kept for an unfinished deploy" (`render::print_held`). A full scan with no Active record compares with the build from the current files. Both list a garbage Namespace or CRD under "Kept" and never delete it (`plan::split_never_pruned`, `lifecycle::never_pruned`); deploy's plan and offline dry run list never-pruned orphans the same way, apart from the orphans they count for deletion. Hard mode sweeps with `SweepScope::Cluster`, so other Kix clusters' objects never reach the plan (it prints how many it skipped and names each other cluster once, from `inventory::Foreign`); an object that also names another cluster's current record is kept (`judge_hard`), and an object naming no record is listed under "Objects with no matching deployment record" and judged only with `--include unattributed`, whether or not other clusters have records. A record's `status.orphansKeptFrom` builds count as that record's cluster's (`Tenancy::from_records`), so a full scan and soft mode agree on whose a kept orphan is. The plan's reasons and notes name the build the run compared with (`the build of active deployment <name>`, or the files' build when there is no Active record). The sweep decides that an object is Kix's from its field managers, so no Kix object is set apart for lacking `kix.run/identity-hash`. Copies a controller made of Kix objects (`ManagedSweep::copies`) are listed under "Copied labels" and judged only with `--include copies` (`judged_objects`); leaving them out does not block `clear_kept`, since they are not Kix's. `--operator` deletes retired (Superseded) Activation CRs; the operator's finalizer only lets them go, since it deletes resources only for an Active, Deploying, or Degraded record. `delete_resources` only prints and counts the steps `prune_guard::delete_in_order` reports as they happen, and that function skips never-pruned kinds, so a caller that forgets `split_never_pruned` still cannot delete one. Soft mode passes a `DeleteOrder` of the garbage manifests, so a stuck delete holds back what it depends on; the edges come from `cluster::edges`: soft mode (`soft_order`) takes them from the Active build and, for a Kix cluster read from revisions, from its revisions; hard mode (`live_order`) takes them from the revisions, or from the live objects' `kix.run/depends-on` notes for a Kix cluster whose records an older Kix wrote. An object no revision names has only the edges derived from content, and a rebuilt kept-orphans revision records none. Each delete waits for the object to be gone with `--timeout` as its idle budget (`deploy::parse_timeout`, default `readiness::DEFAULT_TIMEOUT`, 3 minutes); a stuck one counts as failed (exit 1) and prints the `[K2794]` message, and a held-back one is counted in `Deletions::held`, which like a failure stops `clear_kept`. Hard mode's plan shows `already being deleted, ...` under an object that has a `deletionTimestamp` (`GarbageEntry::deleting`). **Record retention** in every mode (`activation::RetentionPolicy`, `retire_plan`, pure and unit-tested): always keep the `--keep` newest Superseded Activation records (default 10) whatever their age, never more than `--keep-max` (default 50), and beyond the floor retire anything older than `--keep-for` (default 30d; `0` off). The floor counts only records that were ever current (rollback targets), so failed deploys cannot push the last rollback target out; a record superseded out of Failed is judged by the age rule, and `--keep-max` still caps everything kept, retiring the oldest such records first. Newest first by parsed `kix.run/deployed-at`, falling back to `status.failure.at` and then `creationTimestamp` for a record whose deploy never finished (the plan prints that time as `failed <t>` or `created <t>`); a record with none of them sorts oldest; ties break on name. Each retired record is deleted with `Preconditions { uid, resourceVersion }` (`Records::retire`), so a record that changed since the listing (a rollback made it Active again) is refused with 409 rather than deleted. The plan connects to the cluster before the Nix build (fail fast, one connection reused for the deletes). Soft mode never touches records otherwise. Retention bounds how far back a rollback can go. Records no longer cost anything on objects: a Kix cluster read from revisions keeps revisions only for the records it needs (`revision::keep::needed`), and a `Superseded` record names none. A listing failure is an error, never an empty plan. **Kept orphans**: `RecordRetirement` also carries the Active record, and soft mode adds `kept_garbage` (objects only a build in its `orphansKeptFrom` declares, resolved by `baseline::load_kept`) to what it deletes, listed under "Objects that left the build in earlier deploys". After a run with no failed resource deletes, soft and hard mode call `clear_kept`, which removes the field from the Active record when `may_clear_kept` holds: the build gc compared against is that record's build, and gc examined everything (soft mode: every source resolved; hard mode: the sweep was forbidden no kind). It also drops this machine's kept roots. A 404 on delete is "already gone", not a failure, since a kept orphan may have been removed by hand
- `commands/migrate.rs`: `kix migrate domain <cluster>`, the one-off move of a cluster's Kix records off the retired `kix.dev` API group. Builds nothing: taking the deploy lock installs the current group's CRDs (`own_crds::ensure_all`). It always dry-runs first and prints the plan, then copies every Activation record to `kix.run` with spec, status, and history intact, verifies the count, clears the operator finalizer from the old records, and deletes the old CRDs. PackageInstance records are not copied: the next deploy re-creates them. Part of the compatibility layer in `kix/src/legacy_domain/` and goes when that goes.
- `commands/rollback.rs`: rollback to most recent Superseded activation. No Nix build: the target's build comes from `kix::plan::baseline::target_build` (`built_via`, else the cache by hash, refused unless it is the target record's build), as an `InstallableBuild` through `Build::installable_as_deployed` (a recorded build is installable even from before the domain move, because loading stamps its Kix keys and Kix's own CRDs into the current group). `kix::plan::Planner::rollback` plans it over `Baseline::of_record` and returns the same `Planned` a deploy gets, so the plan, the folds of failed and kept closures, the objects check, the drift overlay, and the migration list are deploy's. From there the direct rollback takes deploy's steps (`commands/deploy/mod.rs`): `preview` (dry run, plan document, printed plan), `refused` (stop before any write), `start`, `confirm`, and `run_planned` (`refuse_before_writing`, the engine run, the closing summary, and the local build cache), with `Command::Rollback` choosing the words and `RunOptions::rollback()` the settings (stop at the first failure, no `--on-error`). Before the preview, rollback runs deploy's `migration_gate(&Planned, Command, Runner)`, so it stops on a stateful migration until `--accept-migrations`, as deploy does (`Runner::Operator` with `--operator`, which always prunes); `plan::migrations::stop` takes the `Command` for its wording and prints `[K3354]` for a rollback. `--operator` writes a request on the target record (see the operator's **Requests**). `kix history` is the read-only history view: enumerates Superseded activations with name, identity-hash, timestamp, source store path (`built_via`), `previousActivation` link, and local-store availability, then exits without prompting, and supports `--output json|yaml` for scripting. The interactive selector and `kix history` share `print_superseded_entries()` so both views show the same columns. Before applying, the confirmation modal renders the package-grouped diff via `plan::print_checked` against the current Active CR so the operator sees what flips. History is bounded by `kix gc` retention (at least 10 newest, at most 50, nothing older than 30d beyond the floor, by default), so `kix history` is finite and a `previous:` link may name a retired record
- `commands/logs.rs`, `commands/port_forward.rs` (`kix logs`, `kix port-forward`): thin wrappers that build the cluster, resolve `<package>` to its primary workload (Deployment / StatefulSet / DaemonSet) via `commands/workload.rs::resolve_package_workload`, extract `spec.selector.matchLabels` as a `kubectl -l` selector, then `exec` into the runtime's `kubectl logs`/`kubectl port-forward` (`kix::runtime::Tool::Kubectl`). `--context` is forwarded; logs support `-f/--tail/--since/-c/-p`; port-forward accepts multiple port specs and `--address`.
- `commands/doctor.rs`: `kix doctor`: locates the Kix runtime, checks `manifest.json` against the program versions compiled into Kix, and verifies the SHA-256 hash of every file and symlink target in `manifest.json`. It also reports the project's builder and where it was chosen (`kix.toml` under `--flake`, the default, or `KIX_TEST_BUILDER`), and fails when `kix.toml` is invalid or names a builder this Kix cannot use. It reports the version of Kix the project uses from `flake.lock` (`flake_lock::project_kix`), fails when that is not the running Kix or Kix cannot read it, and warns when the project is in Git and Git does not track `flake.lock` (`untracked_lock`). Under the `nix` builder it also reports the machine's Nix (`system_nix::version_line`, failing for Nix older than 2.24, Lix, or no `nix` on `PATH`), and whether `allow-import-from-derivation` is on (`nix config show`, a warning when off). Each line starts with ✓, ! or ✗ and a short name for the check; the runtime's location appears only when `KIX_RUNTIME_DIR` set it, and a problem's detail and fix follow on indented lines.
- `commands/workload.rs`: shared by logs/pf: builds the cluster (`commands::build_flake`), finds a package by instance name (exact match, ambiguity error with qualified suggestions, or `namespace/name` form), walks its `resource_paths`, and returns a `WorkloadTarget { kind, namespace, name, selector }` using the first Deployment → StatefulSet → DaemonSet it finds.
- `commands/inspect.rs`: `kix inspect FILE`, read-only and offline (`Needs::Nothing`). `kind_of` reads the header's `format`; `summary` checks the whole file with `PlanFile::verify` or `Bundle::read` and, when the check fails, reads the header alone so the summary still shows it with `check.passed: false` and exit 1. `InspectResponse` is the `-o json` summary (`schema/inspect.schema.json`, `SCHEMA_VERSION`); `ObjectResponse` is `--object` (`schema/inspect-object.schema.json`). The part flags (`--plan`, `--graph`, `--receipt`, `--warnings`, `--object`) and `--unpack` refuse a file that fails its check. `unpack` refuses a non-empty folder and a name that is not one path component, and creates each file with `create_new`. Format modes: `Inspect` (text, json, yaml), `InspectPart` (json, yaml), `InspectUnpack` (text).
- `commands/export.rs`: dump built cluster manifests as plain Kubernetes YAML for exit-strategy handoff, with `--with-kix-metadata` for audit bundles, or with `--interface <consumer>` to print or write (`--out <file>`) the exact consumer interface JSON bytes from `BuildFiles::interfaces`. Manifest export walks the freshly-built `StoreGraph` (same mechanic as `diff.rs` build-to-build mode) and writes each manifest as `<out>/<namespace>/<Kind>-<name>.yaml` via `manifest::serialize::manifests_to_yaml`. By default it strips `kix.run/*` annotations using `manifest::hash::strip_kix_annotations` and drops Kix-internal CRs (Activation, PackageInstance) producing neutral YAML a downstream consumer can `kubectl apply`. `--with-kix-metadata` preserves stamped provenance annotations and Kix-internal CRs for compliance evidence
- `commands/out.rs`: `kix out <cluster> <instance> [<field>] [--parts]`: evaluates one instance's exported `out` attributes (summary table, dotted field value, or `raw` part names) via `kix::eval::nix::eval_instance_out`, supporting `text`, `json`, and `yaml` output (`out.schema.json`, `out-parts.schema.json`). In text mode, scalar strings print raw and structured values print pretty-printed JSON.
- `commands/out_dir.rs`: `first_foreign_entry(dir, top_files)`, the one check `kix export --force` and `kix snapshot` run before they delete an existing output directory: it holds only subfolders, `.yaml` files, and the named top-level files (`README.md` and `kix-snapshot.json` for a snapshot), and no symlink. Otherwise the command refuses.
- `commands/operator.rs`: shared helpers for operator mode: `connect_and_verify()` (discovers, opens `Records`, which runs the domain gate, and lists one record to check access), then `apply_activation()`, `watch_activation_progress()`, and `wait_for_deletion()`, which take the `Records` it returns
- `commands/status/`: `kix status [cluster]`, a renderer over `cluster::observe`. `mod.rs` connects, reads the Kubernetes cluster's UID and version (`KubernetesId`) and each cluster's platform interface notes, and errors (exit 1) when the named cluster has no current record, or, without a name, when no Kix cluster has one. `document.rs` turns the `Observation` into `StatusDocument`, the `-o json|yaml` answer (`kix-cli/schema/status.schema.json`, `SCHEMA_VERSION`): clusters, packages (by `namespace/instance`, cluster-level last), and per object `present`, `drift`, `ready`, `problems`, and `not_checked`. An object with `ObjectView::deleting` gets the problem `deleting` under every check, in place of `changed` and `not_ready`, with `deleting_since` and `finalizers`. Each cluster's `leaving` lists `ClusterView::leaving`, counted in `Summary::leaving` (not in `resources`) and narrowed by `--package`; `deleting` and `leaving` both make the exit 2, and `text.rs` prints `leaving` under "Left the build, still being deleted". `--check` (repeatable) selects the checks (`document::selected`); a missing object is a problem under every check, a `Presence::Unknown` object (its kind answered 403) or one with no stamp or Kix fieldset is not checked and passes. `Summary::ok` counts only objects with no problem that were checked, so `not_checked` objects are not also `ok`. `--package` takes `namespace/instance` or the instance name; one that matches nothing lists the packages, or the five closest by Jaro-Winkler (`strsim`) when there are more than ten (`document::no_such_package`). `StatusDocument::exit` gives `Exit::StatusFoundProblem` (2) for any problem, `Exit::Failure` (1) when a record lists no objects (`ObjectsFrom::Unknown`), else 0. `text.rs` renders one line per package, the problem objects grouped by package, a summary, and the `kix deploy <c> --reconcile` hint (`text::next_step`), which adds `--force-conflicts` and names the managers when a changed object has a `foreign_owners` entry with `unshared_paths` (fields that manager owns and Kix does not), because the deploy can stop only on those fields. A manager that shares every field with Kix changed none of them. Status has no build, so it cannot leave out a field Kix never applies; `-v` (`Detail::Everything`) lists every object, `-q` (`Detail::Problems`) only the problems. Declares `Needs::Nothing`: no project, no evaluation. Wording is checked by insta snapshots in `commands/status/snapshots/`. `--from-objects PATH` (repeatable: a file, a folder of `.json`/`.yaml`/`.yml` files, or `-`) reads `kix::cluster::saved::SavedObjects` instead of a session: `read_cluster` takes a `Source` (`Live` or `Saved`), marks the saved discovery `Discovery::partial`, reads the UID with `KubernetesId::saved` (no version, no note for it), and errors through `no_saved_deploy`; the cluster argument is taken as the records' name, with no project lookup. Each resource also carries `uid`, `resource_version`, `placement` (`instance` or `cluster_level`), `instance`, `lifecycle`, `records`, `needs`, `applied_hash`, and `not_checked_reason`; each cluster has `kept_orphans` (`ClusterView::kept`, placement `kept_orphan`) and the document has `copies` (`Observation::copies`), `kubernetes.from_objects` only for saved objects. Additions only, so `SCHEMA_VERSION` stays.
- `commands/check.rs`: `kix check`, three steps. (1) `eval_cluster`, which is where every build-time check runs: constructor validators, error-level scorecard findings, and the cross-resource resolution checks (`kix/lib/eval/validate.nix`, run by `buildCluster`) all surface here as an eval failure; (2) the scorecard report (`scorecard_row`). The report's `accepted` list (findings that a package's `accept` entry or an accepting entry of the cluster's `scorecard.exceptions` covers, `kix/lib/scorecard.nix`) goes into the row's own `accepted` field, outside `findings`, the row's counts, and the text list. `list_findings` prints one line that counts them by who accepted (packages, grants, this cluster) and counts the report's `rulesOff` (`accepted_summary`), and lists both under `-v`, each rule that is off with the reason its `scorecard.levels` entry gives. In JSON the row holds `findings`, `accepted`, `summary` (`errors`, `warnings`, `info`, `accepted`), and `rules_off`; (3) when the build has a Secret with a SOPS file it can read, the `sops` row from `cluster::check_sops_files`, which reads each file without decrypting it (rule `kix/sops-file`), counts as checked (`files`) only a file `cleartext` read or refused, counts in `skipped` a file it returned `None` for (another format, unparsed, or no `sops` block), and counts in `not_read` the files whose path does not resolve on this machine; the row is shown when the build names any SOPS file, even if none was checked. When the evaluation passes, the eval row lists the Kix library's warnings that are not scorecard findings (`ClusterOutput::warnings`, taken from `Build::warnings`, which reads the build's `kix-warnings.json`, which `libraryWarnings` in `kix/lib/eval/cluster.nix` writes). That file holds only the warnings at `warning`: the library drops one the cluster's settings turn off, and puts one at `info` or accepted into the scorecard report as a finding. Each finding is the warning's `LibraryRecord` fields plus `severity`, and the text output is `library_record::describe_warnings`. Every other command that evaluates a build prints the same text to stderr through `output::library_warnings`: `kix build`, and every command that loads its build with `commands::build_flake` (`plan`, `deploy`, `bundle`, `diff`, `export`, `migrate`, `gc`, `logs`, `port-forward`, and `compliance`). Kix shows Nix's trace output only for a failed evaluation, so this file is how those warnings reach the user, and a cached evaluation keeps them. The library traces scorecard warnings but leaves them out of that file, so each warning appears once. `-o sarif` (`CheckResponse::sarif`) prints SARIF 2.1.0, built from the rows, so a failed evaluation becomes one finding and each library warning a result of the rule `kix/library-warning`. SARIF leaves the `accepted` list out, and with `-v` holds each entry with a `suppressions` entry (`inSource`, `accepted`, the reason). `--fail-on <info|warning|error>` (`FailOn` in `cli/kix-cli/src/cli/build.rs`, default `error`) changes the exit status only: `findings_at` counts the `findings` of every row at that level or above, never the `accepted` list, and `run` exits 1 when there is one, with a line on stderr that says so when no row failed. No schema or deprecated-API tool runs over the rendered manifests here, and nothing in it reads the flake `checks` output: schema validation is the `schema-cluster-<name>` flake check (`kixChecks.schemaCheck` in `kix/checks.nix`, kubeconform), exported by `mkFlake` for every cluster (for Helm clusters in a default `kix` project it fails under `nix flake check` at the first chart; CI runs `scripts/cluster-checks.sh` over `kix build` output)
- `commands/list/` (`mod.rs`, `resources.rs`, `images.rs`, `image_options.rs`): `kix list`. `image_options.rs` prints a cluster's `imageSources` (`eval/image_sources.rs`), which the library gives without running the cluster's checks, so it works for a cluster that does not build. `mod.rs` lists clusters and packages and sends `kix list resources` to `resources.rs`, which counts a build's resources by namespace and kind. It also reads the `kix.run/cloud-identity` record of each ServiceAccount and lists the bound ones with their subject in the form the identity's cloud accepts (`cloud_subject`: `system:serviceaccount:<ns>:<sa>` for IRSA and Azure, the Google member or principal with `<project-id>` and `<project-number>` placeholders listed in `subjectPlaceholders`, and none for EKS Pod Identity), the Kubernetes subject, mechanism, and identity fields, as `cloudIdentities` in JSON, for the cloud-side trust or binding. `images.rs` is `kix list images`, every container image in a cluster activation. Extracts image refs from pod specs across Deployments, StatefulSets, DaemonSets, Jobs, CronJobs, and Pods (including initContainers and ephemeralContainers). Default text output is one image per line (suitable for `xargs docker pull`). `--sources` adds per-image resource provenance. `--output json` emits structured `[{image, sources: [{kind, namespace, name, container}]}]` for scripting. Primary use case: airgap preloading (`kix list images <cluster> | xargs -P4 -I{} docker pull {}`)
- `commands/pin.rs`: `kix pin`, the promotion verb. Four subcommands over a pin file, committed JSON recording what each image reference resolved to. `set <key> --tag <t>` asks the registry for the tag's manifest digest, refuses a tag that is not there, and rewrites the file; a key `<namespace>/<instance>` is an instance pin (`kix::pins::PinKey::Instance`) for `image` or the option `--option <path>` names, which needs `--repository` when new and no `--init`; `rm <key>` removes an entry from either map; `check --key` and `list` cover both maps; `--init` creates the file or adds a key, `--no-resolve` writes a pin with no digest and says so, `--digest` records a digest you already have, and `--force` overwrites a file that Kix did not write. `--hold-back <reason>` writes `holdBack` on an instance pin, which makes the file version 3; the library refuses to build an instance whose pin is older than its package without one. `--note` or `--hold-back` alone on an existing pin changes only that text, without a registry. `check` verifies every recorded digest is still present **by digest, not by tag**: a moved or deleted tag whose digest still runs is a warning, because there is nothing the author can do about it; a missing digest is a failure. `check --source-rev <rev>` is the freshness assertion, failing when a pin records a different source revision, which is the only way to catch a promotion step that did not run. It declares `Needs::Nothing` (like `completions` and `status`): it needs no flake and evaluates no cluster, because the state in which a pin most needs fixing is the state in which evaluation is unhappy about it
- `commands/pin/locate.rs`: finds the pin file when `--pins-file` is absent. It checks the working directory, then the directory named by `--flake` without evaluating the flake, then the git root. At the git root it accepts `pins.json`, or a single `*pins.json` file whose header declares `managedBy`. The marker prevents unrelated JSON files from becoming candidates. The scan does not follow symlinks or run outside a repository, and it refuses to choose when several candidates remain. A flake cannot declare the source path directly because a path literal evaluates to a Nix store path; recovering the original path would require evaluating the flake, which this command avoids
- `select.rs`: chooses which installed Kix runs before clap parses the arguments, and hands over with `exec` and `KIX_SELECTED_BY`. See "Versions, selection, and installs"
- `commands/self_cmd.rs`: `kix self install|list|prune|upgrade`, over `kix::installs` and `kix::release`
- `commands/upgrade/`: `kix upgrade`, and the check `kix deploy` runs on `kix-upgrade.json`. See "`kix upgrade`"
- `commands/compliance/`: compliance exports for auditors, CI, and compliance platforms. Three subcommands, all built on the same `shared::build_and_load` helper that runs `nix build` + loads the StoreGraph:
  - `sbom` emits a CycloneDX 1.6 SBOM to stdout. Walks the StoreGraph to produce a `platform` root component for the cluster, one `application` component per package (`pkg:kix/<ns>/<name>@<version>` purl), one `container` component per unique image (deduped, with optional SHA-256 digest from `@sha256:` refs, `pkg:docker/...?repository_url=<host>` purl), and one `library` component per flake input read from `flake.lock` (`pkg:nix/<name>@<rev>`). The dependency graph is derived from `StoreGraph::cross_deps` plus per-package image edges.
  - `attest` emits an unsigned in-toto Statement with a SLSA v1 provenance predicate. Subject is the activation identity hash (`nixStoreHash` digest type). `externalParameters` include the flake ref and a BLAKE3 digest of the on-disk `flake.lock`; `resolvedDependencies` carry the git HEAD, every flake input's rev/narHash, and every container image, with a `sha256` digest only when the reference actually carries one. `--builder-id` and `--invocation-id` override the `runDetails` block so CI can stamp its workflow URL. `--from-cluster` reads the deploy receipt off the cluster's active Activation instead of building, so the statement describes what **was** deployed rather than what would be, from a machine that has never built this cluster. Both routes go through `receipt::attestation_from_receipt`, so they cannot drift apart.
  - `receipt.rs` is not a subcommand. It assembles the provenance a deploy writes into the Activation's `status` subresource: flake ref, git commit **and whether the tree was dirty**, the `flake.lock` digest, every input, the Kix and Nix versions, and every image the build renders. It omits the manifests: built manifests carry secret values inline, so storing them would make every deploy record a readable credential archive. `shared::git_state` replaced `git_commit` to supply the dirty flag, and `deploy.rs` prints it above the confirmation.
  - `audit` bundles `scorecard-results.sarif`, `sbom.json`, `provenance.json`, `assessment-results.json`, and `audit-report.md` under `--out` (default `./compliance`). The OSCAL assessment maps findings to framework controls via static Rust tables (see `audit.rs`: SOC 2, ISO 27001, DORA, and NIS2). A control is `not-satisfied` when the scorecard has an unaccepted error or warning whose rule ID starts with one of the control's declared `required_rules` prefixes. Otherwise it is `satisfied` (`satisfied, with exceptions` in the markdown when findings of its rules were accepted or lowered to `info`, which both reports name) when such a rule ran (`rules` in `kix-scorecard.json`) and none is off (`rulesOff`), and `not checked by Kix` in every other case; the OSCAL file names those controls in `remarks`, because OSCAL has no such state. A test checks that each prefix begins the name of a rule in `kix/lib/rules/`. The markdown summary is a self-contained PR-comment-ready report. SARIF generation duplicates the shape used by `kix check -o sarif`.

#### yaml (`kix-core/src/yaml.rs`)

- `yaml.rs`: every YAML read and write in `kix-lib` and `kix-cli`, except the Helm output that `eval/helm_yaml.rs` reads event by event with `granit-parser` (the parser `serde-saphyr` is built on), goes through `to_string`, `from_str`, and `read_options` here, on `serde-saphyr` (pure Rust, the same library kube uses for kubeconfig). Reading follows the YAML 1.2 core schema, so `yes`, `on`, `0755`, and `1_000` stay strings. Repeated keys are an error, nesting stops at 64 levels, and alias expansion is capped at one million replayed events. Writing never folds long strings and quotes strings that a YAML 1.1 reader would take for another type. `cluster/secrets.rs` raises the alias cap for a carried SOPS file so that its own 8 MiB count refuses first.

#### runtime (`kix-core/src/runtime.rs`, `cli/runtime/`)

- `runtime.rs`: locates and verifies the external tools in the Kix runtime (`Tool`: `Nix`, `NixStore`, `Helm`, `Kubectl`, `Sops`, requested with `Want::Shipped` or `Want::Exact(version)`). Looks up the runtime directory in order: `KIX_RUNTIME_DIR` (when set to a non-empty value; empty `KIX_RUNTIME_DIR=""` is ignored), `../libexec/kix` beside `current_exe()` (after resolving symlinks on the `kix` binary) when it contains `manifest.json`, or `KIX_BUILTIN_RUNTIME_DIR` when it contains `manifest.json`. Normal commands verify `<runtime>/manifest.json` (when present) against `cli/kix-core/runtime/programs.json` (embedded via `include_str!`) once per process; `runtime::doctor()` also verifies the SHA-256 of every file and symlink target listed in `manifest.json`. `runtime::tool()` prepares a `std::process::Command`. Helm, kubectl, and sops always come from the runtime. For `Nix` and `NixStore` it follows the `NixRunner` this run uses: `Bundled { root }` (the `kix` and `remote` builders) takes the runtime's Nix, and `use_store()` writes `<root>/etc/nix/nix.conf` (`store = <root>`) and sets `NIX_CONF_DIR`, `NIX_STATE_DIR`, `NIX_USER_CONF_FILES=""`, and `NIX_SSL_CERT_FILE` (resolved from the host's system CA bundle locations), with `init_store()` creating the store database once under a lock; `System` (the `nix` builder) runs `nix`/`nix-store` from `PATH` with no Kix settings. `runtime::select_builder(builder, source)` sets the runner and records where the builder came from (`runtime::builder_source()`) once per process (a `OnceLock` beside `runtime()`), and `kix-cli`'s `commands::select_builder` calls it from `main` before any Nix runs. Under `System`, the first Nix command of a run checks the machine's Nix (`system_nix::check_once`: Nix 2.24 or later, not Lix, `nix` on `PATH`) and fails with `RuntimeError::SystemNix`. Kix writes no `nix.conf` then, so every `nix` call passes `--extra-experimental-features` itself. Without a call (unit tests, commands that read no project), `nix_runner()` returns `Bundled`. `KIX_STORE_ROOT` under the `nix` builder is an error (`RuntimeError::StoreRootWithSystemNix`).
- `cli/runtime/`: builds the self-contained runtime tree (`programs.json` names the version of `nix`, `helm`, `kubectl`, and `sops`, `releases.json` has the hashes of `kubectl` and `sops`, and `.github/bump/runtime_programs.py` moves them once a week; `flake.nix` exposes `.#kix-runtime-spec` from `cli/runtime/default.nix` and `.#kix-runtime` from `cli/runtime/in-store.nix`; `assemble.py` copies the binaries into `libexec/kix/<name>-<version>/`, relocates Mach-O `.dylib` load commands to `@loader_path` on macOS when not `--in-store` (Linux `nix` is a static `musl` binary), and writes `manifest.json`; `legal.py` writes `THIRD_PARTY_LICENSES` and the LGPL source archive; `without-nix.sh` tests the release archive with `/nix` unreachable; `nix-builder.sh` tests the release archive with the machine's Nix as an untrusted user).

#### project (`kix-core/src/project.rs`)

- `project.rs`: reads `kix.toml` beside `flake.nix` in the `--flake` directory (`ProjectConfig::load`). Its keys are `builder`, `library` (`Library::Input` for `"input"`, the default, where the flake input named `kix` holds the Kix library; `Library::OwnFlake` for `"self"`, a flake that provides the Kix library itself; `library_setting` reads it leniently for selection, and any other value is `BadLibrary`, which names both), and the `[upgrade]` table (`min-age = "7d"`, `upgrade_min_age` in days, read only by `kix upgrade`). `builder` is `kix` (the default when the file or key is missing), `nix`, or `remote` (`BuilderKind`); `builder_source` records where the choice came from (`BuilderSource`). Unknown keys, unknown values, and invalid TOML are errors that name the file. `ProjectConfig::check_supported` is the one place that refuses `remote`. `check_agreement` compares the builder with `legacyPackages.<system>.kixConfig.builder`, which the library reads from the same file through Nix and so misses while git does not track `kix.toml`; `eval::nix::eval_activation_index` runs it once per run before it evaluates a cluster (skipped for `KIX_TEST_BUILDER`), and its `ProjectMismatch` names the fix (`git add kix.toml`, `kix upgrade --to <kix>` or merging `mkFlake` for a flake without `kixConfig`, or both values). `KIX_TEST_BUILDER` overrides the file, for Kix's own tests only. A remote flake reference gets the default.
- `flake_lock.rs`: `project_kix` reads the version of Kix a project uses from the release tag of its `kix` input in `flake.lock`; see "Versions, selection, and installs".

#### system_nix (`kix-core/src/system_nix.rs`)

- `system_nix.rs`: checks the machine's `nix` on `PATH` when `NixRunner::System` (`builder = "nix"`) is selected. `check_once()` runs `check_version()` once per process before the first `nix` or `nix-store` subprocess and caches the result in a `OnceLock`: requires upstream Nix (refusing Lix, which reports `(Lix, like Nix)` in `nix --version`) at version `2.24` (`MIN_VERSION`) or later (for `pipe-operators`), returning `SystemNixError` with the builder's `BuilderSource` and instructions to install Nix 2.24+ or set `builder = "kix"`. Also provides `version_line()`, and `import_from_derivation_allowed()` (reads `allow-import-from-derivation` from `nix config show`) for `kix doctor`.

#### pin_library (`kix-core/src/pin_library.rs`)

- `versions.rs`: the `[versions]` table of `kix.toml`; see "Several versions of Kix in one project".
- `pin_library.rs`: `plan(dir, input, version)` pins the input `input` (`kix`, or another input `[versions]` names). `owner_of` reads which input a url in `flake.nix` belongs to (`inputs.<name>.url = "..."`, or `url = "..."` inside `<name> = { ... }`), so a second input on the same url, such as a second version of Kix, is left alone. Then `Plan::apply`, which `kix upgrade` calls for each step and for a project that pins no version. `plan` runs `nix flake metadata --json --no-write-lock-file` once and never reads `flake.lock` on disk, so a project with no lock, or one behind `flake.nix`, can be pinned. The library is the root input named `kix`, found by `flake_lock::input`, whose `InputError` (`Follows`, `Missing`) comes back as `PinLibraryError::Input`. A `path` input is `Folder`, and an input type other than Git, GitHub, GitLab, or SourceHut is `Unsupported`. Unless the input's `original` already names the tag, `retag_flake` rewrites the one string literal in `flake.nix` that names the input's repository and pins what the input pins (no ref, a branch, a commit, or a tag) to the release tag `v<version>`, else `UrlNotFound` or `Edit` with the lines. `apply` writes `flake.nix`, runs `nix flake lock`, evaluates the library version once (`eval::nix::library_version`), and requires it to be the version. On a failed lock or check it puts `flake.nix` and `flake.lock` back.

#### version, installs, and release (`kix-core/src/version/`, `kix/src/installs.rs`, `kix/src/release/`)

- `version/mod.rs` (`Version`, `running()`), `version/policy.rs` (the only comparison of Kix with a library, and the release `Requirement` of `kix self install` and `kix upgrade --to`), `installs.rs` (the versions under `~/.local/share/kix` and the install script's receipt), and `release/` (`index`, `verify`, `download`, and `install` from kix.run). See "Versions, selection, and installs"

#### build_source (`kix-core/src/build_source.rs`)

- `Build` is the build plan and deploy work from, and a caller cannot hold one unchecked. It is the only way a command or the operator loads a build, new or one a record names. Its fields are private and it has two constructors, each doing every check once: `Build::local(build_path)` loads an activation index JSON file (`kix-activation-<cluster>.json`) or a legacy result directory in Kix's local store via `eval::BuildFiles`, validating it (`Build::of_flake(flake, cluster, overrides, status)` runs `eval::nix::eval_activation_index` first, and its `FlakeBuildError` says whether the evaluation or the load failed, so each command keeps its own wording), and `Build::carried(bytes, cluster, read)` hashes the bytes itself, hands them to `read` for a `CarriedBuild` and its `StoreGraph`, and refuses a graph that is not valid or not of `cluster`. `Build::local` also reads the library's warnings from the build's `kix-warnings.json` (`library_record::read_warnings`) into `Build::warnings`; a carried build takes the warnings its `CarriedBuild::warnings` gives, which for a bundle are the header's `warnings`, and cleans every field with `LibraryRecord::printable`, because another machine wrote them. `plan::render` writes warnings into Markdown inside a fence longer than any run of backticks they hold. Either constructor then runs `legacy_domain::check_build` on the graph as loaded and stamps it (`eval::stamp`), in that order, so a graph is stamped once and the check sees it before stamping upgrades it. Everything else comes through accessors that give only checked results: `graph` (stamped) and `into_graph`, `installable` (consumes the `Build` and gives an `InstallableBuild`, or the check's `LegacyDomainError`; `kix plan`, `kix deploy` (with or without `--bundle`), and `kix migrate domain` take only an `InstallableBuild`, while a build a record names, which can predate the domain move, is never refused), `is_local` (the activation cache and GC root, the dirty-source wording), `carried_provenance` (the maker's `Provenance` and the core's SHA-256, for the receipt's `source.bundle.sha256`; `None` for a local build), `sops_sources(placeholders)` (`SopsSources::Local` for a local build; for a carried one, the carried files a Secret names, each refused unless its store path is made from its bytes, as `SopsSources::Carried`, placeholders for `kix plan`), and `deployed_build(identity_hash)` (a carried build's copy of the build a record names, stamped, refused unless the record has that identity hash and it is valid; `None` for a local build). `CarriedBuild` is the seam a build made elsewhere implements, inside or outside the crate: `sops_files`, `provenance`, and `deployed_build`, each a claim the `Build` checks. `Provenance` lives here; the bundle header re-exports it.

#### plan (`kix/src/plan/`)

- `planner.rs`: `Planner::new(PlanFlags, &dyn Fn(PlanEvent))`. `run(InstallableBuild, &OldSide) -> Planned` connects unless `OldSide::LocalCache`, loads the baseline, and runs `plan`. `plan(build graph, cluster, &Baseline, Option<&Client>) -> CheckedPlan` with a client lists the build's kinds (`read_live`), computes the changes (`Baseline::changes`, writing again the unchanged objects the cluster no longer holds, and the kept-orphan list), keeps apart the orphans another Kix cluster deploys (`keep_shared`, under `cluster`, the name the records were found by), builds the `DeployPlan` and the `PackageDiff`, and runs the objects check, refused with `PlanError::Unshown`. `Planned` is plain data with public fields: the build, its manifests, `connected: Option<Connected>` (the client and the `LastRuns` the plan read with it; `None` under `--offline`, so code cannot ask a cache-made plan what only the cluster answers), the baseline, the migration pairs, and the `CheckedPlan`. Its manifests stay private, so `Planned::annotate_record`, which refuses Kix's own keys, is the only way to change them. `CheckedPlan` is made only by the check: its fields are private and read through accessors, and the only changes after the check are `Planned::annotate_record` (`--record-annotation` on the record, refused under Kix's own domain), `Planned::overlay` (the dry run's answers in the package diff, returning `Differences { drift, earlier }`, or `None` without the deployed build; a live value that differs from the deployed build and equals the value in a folded record's build, compared exactly by `origin::ThreeWay` against `Overlay::folded`, is labelled `applied_by_earlier_deploy` and listed in `Plan.earlier_deploys` instead of the drift), and `CheckedPlan::keep_shared` (a plan made without a client, once connected; it only removes orphans from the prune), and `CheckedPlan::read_last_runs` (it replaces rerun Jobs whose last run failed, which `objects` already lists as re-applies, and returns `LastRuns`: `Read { failed }` with the unchanged Jobs whose last run failed, or `Unreadable` when Kix could not read one, so the run reads it itself). `Planner::run` reads them when it connects and keeps the answer in `Connected`; `Planner::rollback` reads them the same way; `kix deploy --offline` reads them once it connects. Only that read makes a `LastRuns`, and `CheckedPlan::work(&LastRuns) -> Work` (`Nothing`, `JobsOnly`, `Changes`) and `CheckedPlan::start(client, &LastRuns) -> Start` take one, so nothing can ask whether there is work before the plan has read the cluster. `start` returns `Start::Nothing { superseded }` after marking the Failed records the plan folded in Superseded (no run finalizes them), and `Start::Run` otherwise. `CheckedPlan` also keeps the record's manifest (created before the first node), the Failed records the baseline folded in (superseded on finalize), the Kix cluster the check found its records and shared orphans by, and the baseline's manifests (which order the prune); `annotate_record` writes the record copy too. `CheckedPlan::dry_run(Target, config, observer)` runs the engine over the plan through `ops::DryRun` and returns the apiserver's answers with the result (`kix plan`, `kix deploy`'s preview). `CheckedPlan::run(Target, receipt, config, observer)` is how deploy and rollback reach the engine, with the prune policy and conflict handling of the flags the check used. It builds the run's `ops::Cluster` itself, with the cluster, prune policy, conflict handling, old manifests, and the Activation record's name, identity hash, manifest, kept-orphans list, and consumed Failed records all from the checked plan, so the run finalizes and prunes under the cluster the check used and writes the record the check saw; it returns the `status.orphansKeptFrom` finalize wrote with the result. The caller supplies a `Target` and, for a deploy, the receipt. `Target::connect(client, sops)` is the only way to make a `Target`: it discovers through its own client, so the run's records are opened from what that cluster serves, and callers read `Target::discovery` for their own checks. Rollback refuses a target whose build names another Kix cluster than the one it found its records by. `scheduler::run_deploy` is private to the library: the only other way to it is the operator's `live::LivePlan`. So are the writes a run makes on its own: `apply::apply_resource`, the migration write (`migration_write::write`), the revisions and their `status.applied`, and the record lifecycle writes `Records::begin_deploy`, `fail_deploy`, `record_waves`, and `finalize_deploy`. The one way in to a write outside the engine is `prune_guard` (`PruneGuard::new`, `PruneGuard::delete`, and `delete_in_order` stay public), because `kix gc` and the operator's finalizer delete through it. `Baseline` has no public constructor but `of_record`. Connected, the one planner decides what a folded (`Failed` or `Partial`) record left: it takes in an object that record's revision names only when the live object carries the build hash the revision gives it (`decide::Ledger`; from the notes, `kix.run/activations`, for a Kix cluster not migrated). Every apply stamps that hash (`apply_resource`, which fails when it cannot), and an object a run left unchanged is in the Active closure, so the folded builds then list only what their deploys created, and the orphans, `status.orphansKeptFrom`, and its GC roots follow. `PlanEvent` and `PlanError` are in `mod.rs`. `PlanFlags::prune_policy` (in `document.rs`) says what a run's prune deletes. Rollback runs `Planner::rollback` (`run`'s tail, `planned`, over `Baseline::of_record` instead of a connect and `of_cluster`), which loads the current record's build through `record_graph`; when it cannot (not on this machine, will not load, or another build), the rollback says so, compares with no current build, and lists the current record as unexamined in the target's `orphansKeptFrom`, so a later prune that can read it removes its objects. A current record with no identity hash names no build to look for and cannot be listed, so the rollback says so (`PlanEvent::ActiveWithoutHash`) and points at `kix gc --full-scan`. The objects check's tests (`plan_bound_tests.rs`, `kix-bundle/tests/plan_bound.rs`) run `plan`
- `decide.rs`: the one planner every connected plan uses; see "Baseline: what a plan compares against". `Ledger::of(&Tenancy, take_in_stopped)` reads the ledger from revisions of a tenancy that holds the conversion a run writes first (`planner::ledger_for`), and refuses when the tenancy could not read something about this Kix cluster or every Kix cluster.
- `offline.rs`: `compare`, the check `kix deploy --offline` runs once it connects: the plan made again from the live cluster (`Planner::recheck`) must write and delete what the confirmed offline plan did, else `OfflinePlanDiffers`; see "Offline" above.
- `live.rs`: the operator's plan. `LivePlan::sweep(client, &activation, &desired, revisions, deploys)` takes the Activation record being reconciled, discovers, opens the records past the domain gate (`LivePlanError::Domain`; a failed discovery or sweep is `LivePlanError::Fetch`), sweeps the live objects of the record's Kix cluster (`live::cluster_of`: the `kix.run/cluster` label, else `spec.cluster`; `SweepScope::Cluster`), decides the changes through the one planner (`decide::decide`, with `made` holding every object the build's revisions name; its ledger comes from revisions, read after the conversion of the records an older Kix wrote, for a deploy and a repair alike), keeps out the orphans another Kix cluster's current build contains, and builds the engine plan from the changes (failing on a graph error or a malformed import marker). `LivePlan::read_last_runs` reads the last runs of its Jobs through the same `DeployPlan::read_last_runs` the CLI's plan uses, so a failed Job under `kix.run/rerun` runs again; the operator calls it only when it starts a Queued record (`Reconcile::Start` in `kix-operator/src/controller.rs`), never on a resume or a repair, which it retries. The `LivePlan` it returns carries the counts, the shared orphans, and what the sweep left out for the operator's logs, and `LivePlan::run(manage_lifecycle, config, observer)` runs the engine with `PrunePolicy::Delete` and the operator's record settings: its lifecycle written only with `manage_lifecycle` (drift correction leaves it alone), no receipt, no record manifest, no conflict takeover, and never marked Failed on abort. `sweep` is the only way to make one, so the operator's plan is always one made from the live objects and its run writes the record it was made for. No check holds it to a package diff. The operator runs for months, so a plan keeps as little as it can: the listing (`inventory::Listed`) hands out `Arc<DynamicObject>`, clones of a `Tenancy` share its records and revisions, and `Prior::manifests` stays empty when there is no orphan, because only the prune reads it. `kix-operator/src/main.rs` says why the operator runs on two worker threads.
- `baseline.rs`: the from-side of a plan, shared by deploy, rollback, and soft gc: `Baseline` (the Active record, where its closure came from (`ActiveSource`), the failed and kept closures), made by `of_cluster`, `of_cache`, and `of_record`; `Baseline::changes` (detect, fold failed, fold kept, `--reconcile`), `orphans_kept_from` (the `KeptOrphans` the new record's list is made from), `manifests` (the merged set for display and prune ordering), `ran` (every closure the cluster ran, for the objects check), and `diff_side` (the old side of the package diff); `load_kept` (gc uses it too), `record_graph`, `active_build_dir`, and `sync_kept_roots`, which keeps the GC roots for the listed builds. See "Baseline" above.
- `mod.rs`, `diff.rs`, and `redact.rs`: `PackageDiff`/`PackageChangeDiff` types, `diff_graphs()` for package-level comparison (in `diff.rs`), `split_never_pruned()`, and `document::Packages::of(&PackageDiff, Detail)` (the `packages` section of the `Plan` document). Every format the CLI prints, JSON, YAML, text, and Markdown, starts from the same `PackageDiff`, so they stay in sync. A removed resource whose kind `lifecycle::never_pruned` protects (Namespace, CRD) is never shown as a deletion in any format: `PackageChangeDiff::removed_and_kept()` splits it out, and JSON puts it in `kept_resources`. How much the JSON says is `document::Detail` (`--detail` on `kix diff` and `kix plan --read-only`): `Plain` gives each `modified_resources[]` entry `diff_count`; `Fields` adds `changes`, one `{path, change, old?, new?, labels?}` per field (`change` is `added`, `removed`, or `changed`; old to new); `Manifests` adds to that a `manifests` object on each package entry (`changed[]`, `cluster_level`, `added[]`, `removed[]`), `{"<display id>": {"old"?, "new"?}}` for every modified, added, and removed resource (kept ones left out), read through `ManifestIndex` (`redact.rs`): the two graphs for `kix diff`, and for `kix plan` the live object and the dry-run result of each object the apiserver answered for (`ManifestIndex::answered`). A Secret's `data` and `stringData` values read `SECRET_NOT_SHOWN`, and its `kix.run/content-hash` and `kix.run/applied-hash` and every `checksum/*` annotation read `HASH_NOT_SHOWN`, or the `CHANGED` form of each on the new side when the old side holds a different value at the same path (so a line diff of the two manifests still shows it); a field change over `MAX_SHOWN_VALUE_BYTES` (16 KiB serialized) is listed as its parts (`redact::shown_changes`, splitting with `Difference::parts` from `kix-core`), down to parts that fit or cannot be split, and a part still too large reads `(N bytes, not shown)` with the RFC 8785 SHA-256 of the shown value in `old_sha256`/`new_sha256` (none for a Secret). One `SplitBudget` serves the whole plan (`FieldChange::all_of`), spent in order of package key, resource, and difference index, so the split changes stay under the plan file's header caps; a change past it stays whole with a note and hash. A manifest over `MAX_SHOWN_MANIFEST_BYTES` (3 MiB, the apiserver's request body limit) reads `(N bytes, not shown)`. Literal `env` values and ConfigMap data are shown as they are. A removed package lists its kept resources too (`PackageInfo::kept`), and every JSON package entry (`added[]`, `removed[]`, `changed[]`, `cluster_level`) carries a `kept_resources` list of display ids, empty where nothing is kept; `added[]`/`removed[]` `resources` is the package's total, kept included. `PackageDiff::resource_totals()` feeds the "changed in content" count of the text summary and markdown, which leaves kept resources out and counts them as kept. `without_secrets` (`redact.rs`) hides the same values for the text plan. `PackageDiff::labels` holds one label list per entry of a resource's `resource_diffs`. `fixtures` (tests and the `test-util` feature) builds the small graphs the library's and the CLI's diff tests compare
- `objects.rs`: `of` (the writes and deletes of a deploy, each matched to `PackageDiff::shown` or a re-apply, or `Unshown`), and `digest` (the document's `objects_digest`); see "Writes the plan shows". The re-apply set holds the object and object hash of every old-side manifest, with no identity-hash filter, so a plan without the deployed build still matches live objects that carry no notes
- `document.rs`: the `Plan` document a plan file holds and `kix diff` and `kix plan --read-only` print (see "`kix plan`" above), `Checked<T>`, `NotCheckedReason` (its committed-schema test is in `kix-cli`), `Packages::take_manifests`, and `drop_field_changes`
- `file.rs`: plan files (`.kixplan`): `write`, `graph_of`, `PlanFile` (`open`, `verify`, `file`, `old_manifest`, `new_manifest`, `header`), `Header`, `ShownObject`, `Rollout`, `FileEntry`, `PlanFileError`, and the caps; see "Plan files" above
- `origin.rs`: three-way labels: `ThreeWay::label`, `label_live` (diff against live), `label_builds` (diff `--from <build>`), and `value_at`, which reads a diff-engine path (`$.spec.containers[web].image`) out of an object
- `server.rs`: `Overlay`, which replaces each answered object's package-diff entry with the dry-run field changes and labels them, and `field_changes`/`comparable`
- `saved.rs`: `kix deploy --plan`: `unusable` (no `objects` or `objects_digest` (a `kix diff` or `kix plan --read-only` plan), an `objects_digest` its `objects` do not give (an edit), `made_by: builds`, and sections that do not match `made_by`: a `dry_run` plan with no `flags` or with conflicts, admission, or prune not checked, a `live_read` plan with `flags`, which only an edit produces; and a `live_read` plan whose drift is not checked: a diff of a snapshot, or one made without the deployed build), `flags_for` (the saved plan's planning flags; a command-line flag the plan was made without is an error, a `flags.prune` policy given on the command line must be the plan's, and a `kix diff` or read-only plan refuses `--prune`, `--prune-first`, `--force-conflicts`, `--reconcile`, and `--accept-migrations`), and `compare(reviewed, fresh) -> Comparison` (cluster; new `identity_hash`; `objects_digest`, refused when either is missing or they differ, with the writes and deletes that differ named (`Rule::Objects`); deployed `identity_hash`, or the record name when a record has none; the deploy lock's generation (`head.generation`, `Rule::Generation`, skipped when the reviewed plan has no `head`); flags; new conflicts by resource and admission refusals by resource and reason; new `reverted` drift by resource and path, or one whose managers or shown live value differ; new `delete` prune fates; and, for a `dry_run` plan, objects newly in `not_checked`, whose refusals and drift a dry run could not see). A rule the reviewed plan did not check is `skipped`; a different `kix` is `kix_differs`, never a mismatch: the objects digest already holds the deploy to the reviewed objects and files, and the binary is chosen by whoever deploys. `commands/deploy/` (`saved_plan.rs`) exits `EXIT_STALE` (4) on a mismatch, loads the plan file (`load_saved_plan`, `PlanFile::verify`; its SHA-256 is printed and in the JSON as `plan_sha256`) before any build, compares after `plan::document`, passes the merged planning flags to `run_deploy_async` (the apply never reads `args.plan`), and `check_saved_plan` is `--plan` with `--dry-run`, which exits 4 when stale, 3 when it matches but the deploy would stop (`doc.stops()` or migrations not accepted), and 0 otherwise

#### eval (`kix-core/src/eval/`)

- `store_graph.rs`: **central data structure.** `StoreGraph` holds the full in-memory DAG: `PackageNode` (instance_name, namespace, version, resource_paths, cross_deps) and `ResourceNode` (store_path, manifest). Built from a `BuildFiles` (an activation index JSON file `kix-activation-<cluster>.json` or a legacy result dir's `kix-packages.json`) + `nix-store -q --graph`, reading manifest bytes from Kix's local store via `store::disk_path`. `assemble` (public, shared by every reader of a build) reads each manifest's bytes once, parses them with `manifest_json`, and fails on one it cannot read or parse, and on a package with no `spec.instanceName`. `validate()` runs on every build, whichever reader read it: each manifest's kind, `apiVersion` parts, name, and namespace one URL path segment each (not empty, `.`, or `..`, no `/`, `%`, `?`, `#`; kube-rs puts them in request paths unescaped); each object (kind, namespace, name) once; one Activation record, at `activation_path`, whose `kix.run/cluster` label is the index's `cluster`; each package's PackageInstance among the resources; one package per namespace and instance; and only import markers listed by more than one package. It does not run on `synthesize`'s graphs. `StoreGraph::synthesize(manifests, reference)` builds one from a flat set of stamped manifests instead (live objects' Kix-owned view, a snapshot, an export), and `synthesize_placed(manifests, reference, indexes)` places a manifest whose identity hash one of the `package_index::RecordPackageIndex`es lists where that index puts it before the rules below: a manifest whose kind, namespace, and name the reference holds goes where the reference puts that identity (under every package listing it, as a package's PackageInstance, or at cluster level), and only an unknown identity groups by its `kix.run/package[-namespace]` annotations, where every PackageInstance except an import marker stamped with another package makes a package (resources or not); a package sits at its PackageInstance's store path, `resource_owner` is filled, and a manifest reuses the reference's store path and manifest when its identity hash names a reference manifest of the same kind, namespace, and name (the deploy's skip rule); any other manifest keeps its own content-named synthetic path, so `plan::diff_graphs` sees the change. Used by `deploy` (previous state when the store path is gone) and `diff` (live and `--from <manifest dir>` sides)
- `build_files.rs`: `BuildFiles::read(location)` reads either an activation index JSON file (`kix-activation-<cluster>.json`, written by `builtins.toFile` with `version`, `activation`, `packages`, `scorecard`, `extraImages`, `imageSources`, `interfaces`, and `warnings`, which a build made by an older library may leave out) or a legacy activation result directory of symlinks (`activation`, `kix-packages.json`, etc.), mapping logical `/nix/store/...` paths to their physical paths in Kix's local store via `store::disk_path` and `store::real_path`.
- `derivation.rs`: minimal ATerm `.drv` parser (`Derivation::parse`) used by `helm.rs` to inspect `kix-helm` placeholder derivations (`outputs`, `input_drvs`, `input_srcs`, `builder`, `args`, `env`) when Nix evaluation needs a Helm chart fetched or rendered.
- `helm.rs` and `helm_yaml.rs`: rootless Helm chart fetching and template rendering without the Nix build sandbox. In `kix/lib/helm.nix`, `fetchHelmChart` and `importChart` emit `derivation { system = "kix-helm"; builder = "kix"; ... }` and read the output back with `builtins.readFile` (import-from-derivation). When `nix eval` hits an unbuilt `kix-helm` derivation, it fails with a message naming the `.drv` or output store path; `helm::pending` (called from `eval::nix::eval_with_helm`) inspects the `.drv` (walking `input_drvs` first so `fetch-chart` runs before `render-chart`), checks that the flake's `kix/lib/helm-versions.json` matches the Helm versions in the Kix runtime, runs the runtime's `helm pull` / `helm template` (Helm 4 by default or Helm 3), converts the multi-document YAML stream to a JSON array in Rust (`helm_yaml::to_json`, matching `yq -o=json '.'`), registers the output in Kix's local store (`nix-store --add-fixed` for fetched tarballs, or `nix-store --dump` + `nix-store --load-db` to register the rendered output at the `.drv`'s input-addressed output store path with its real NAR hash), and `eval_with_helm` retries `nix eval`. Before it runs any Helm, `helm::unshipped` checks every wanted version against the Kix runtime, and a missing one is `HelmMismatch`, which names the library's version and takes its next step from `policy::library_next_step`. Under the `nix` builder the library's nix route renders charts in ordinary derivations, so `eval_with_helm` runs `nix eval` once and never calls `helm::pending`. A `kix-helm` placeholder there is `KixEvalError::PlaceholderUnderNix` (a bug), and Nix's refusal to build during evaluation is `KixEvalError::ImportFromDerivationDisabled`.
- `manifest_json.rs`: the one parser for a build's manifests and `kix-packages.json` (`parse_manifest`, `parse_index`). Refuses a repeated key, serde_json's reserved `$serde_json::private::` key prefix, and nesting past 128. Every reader of a build uses it, so a build in the store and a bundle read the same bytes as the same value.
- `store_path.rs`: Nix store paths computed from content (text paths for `builtins.toFile`, source paths for `builtins.path` of a file, executable or not), so a bundle's paths can be checked without a Nix store. `name_of` accepts only names Nix's `checkName` accepts
- `store.rs`: manages Kix's chroot Nix store root (`bundled_store_root()`: `$KIX_STORE_ROOT`, or `$XDG_CACHE_HOME/kix/store`, or `~/.cache/kix/store` on both Linux and macOS; `store_root()` returns it as `Some` under the `Bundled` runner and `None` under `System`, where every helper leaves `/nix/store` paths unchanged) and translates between logical `/nix/store/...` paths and physical `<store_root>/nix/store/...` paths (`disk_path`, `real_path`, `canonicalize`). Also manages the activation cache at `<cache_dir>/kix/activations/`: `save/load_activation_path()`, `resolve_activation_by_hash()`, `save_activation_path` (registering `<cluster>.root` via `nix-store --add-root`), and `sync_kept_roots` (`<cluster>.kept-<identity-hash>` roots for builds listed under `status.orphansKeptFrom`).
- `evaluator.rs`: `KixEvaluator` wrapping a `Builder` trait with the file cache. `cached` asks the builder for the flake's fingerprint (`Builder::source_fingerprint`) once before the first lookup and again after an evaluation, and stores the result only when the two agree, so a file that changed during the evaluation leaves nothing in the cache. `new_uncached` has no cache and never asks for the fingerprint
- `cli_backend.rs`: **production builder.** `LocalBuilder` shells out to the `nix` commands `runtime::tool` gives (the Nix in the Kix runtime, or the machine's under the `nix` builder): `nix eval --json` of the flake's `kixClusters` (`kixClustersNix` under the `nix` builder, chosen by `eval::nix::clusters_attr`) and `kixPackages` for listing clusters, packages, and cluster info (via `eval::nix::eval_with_helm`, which calls `helm::pending` in a loop whenever evaluation hits an unbuilt `kix-helm` chart derivation), and `eval_activation_index` + a stamped `StoreGraph` for cluster evaluation. Each lookup evaluates the whole flake with an `--apply` function (`eval::nix::read_outputs`), so Nix's eval cache cannot serve its value; `KixEvaluator`'s file cache does that instead. A failed lookup goes through `failed_evaluation`, like a failed cluster evaluation.
- `nix.rs`: every `nix`/`nix-store` command Kix runs (`Tool::Nix` / `Tool::NixStore`, using Kix's local store configured via `<store_root>/etc/nix/nix.conf` and `NIX_CONF_DIR` under `NixRunner::Bundled`, or the machine's `nix` on `PATH` under `NixRunner::System`): `eval_activation_index()` (runs `check_library_builder` once per process to verify `kix.toml` agrees with `legacyPackages.<system>.kixConfig.builder`, then runs `nix eval --raw <flake>#.` with an `--apply` function that selects `legacyPackages.<system>.<kixClusters|kixClustersNix>.<cluster>.activationIndex` (see System resolution), fulfilling any `kix-helm` derivations along the way via `eval_with_helm`), `flake_revision()` (`nix flake metadata --json`, reporting git `rev` or `dirtyRev`), `flake_fingerprint()` (the `fingerprint` field of the same command, which the eval cache keys on), `closure_graph()`, `path_info()`, `add_gc_root()`, and `version()`. `output()` runs a command and reports a failure with the command, exit status, and stderr. A failed cluster evaluation goes through `failed_evaluation`: an error the Kix library raised with `kix.fail` or `scope.fail` becomes `KixEvalError::Library`, read from its `kix-error/1` line (`library_error.rs`); any other error is Nix's, cut by `shorten_trace` to the frames in the project (under the flake directory or `kixLibrary.projectRoot`) when the place nearest the error is in the project, and to Nix's message alone otherwise
- `library_record.rs`: `LibraryRecord`, the one type for the library's errors and warnings (`id`, `rule`, `instance`, `package`, `object` (`LibraryObject`: `kind`, `namespace`, `name`), `option`, `dependency`, `clusterOption`, `message`, `fix`; unknown fields skipped), with `describe` for its text. `rule` is the name of the finding from `kix/lib/rules/registry.nix`, such as `library.noDnsInstance` or `validation.serviceAccountExists`, and `describe` prints it after the id and before the instance. Every warning has one, and a record from a Kix library older than 0.12 has none. `read_warnings` reads a build's `kix-warnings.json`, and `describe_warnings` is the text every command prints for them.
- `library_error.rs`: `parse()` reads the `kix-error/1 {json}` line from the final `error:` block of Nix's stderr (the frames above it quote source that contains the marker) into `LibraryErrors` (a list of `LibraryRecord`). Its `Display` renders the errors as `kix/lib/core/error.nix` writes them, without a stack trace, and adds Nix's trace under `-v`. `kix check -o json` carries the errors as the eval row's `findings`
- `stamp.rs`: `stamp_annotations()`, run by `Build` as it is made, by `Build::deployed_build` on the record's build it returns, and by `kix bundle` on the bundle it reads back to compare with the build (a `CarriedBuild` reader and `CarriedBuild::deployed_build` give unstamped graphs, which `Build` then stamps). It writes `kix.run/*` annotations onto StoreGraph manifests in-place; renames the Record to `<cluster>-<hash12>` so each deploy creates a distinct CR
- `cache.rs`: file cache under `<cache dir>/kix/eval-cache/v2`. One slot file per (flake path + attr + builder + store root), holding the full key, a BLAKE3 of (flake path + flake fingerprint + attr + builder + store root, or a `system-nix` marker under the `System` runner), next to the JSON value. A miss overwrites the slot, so the cache stays bounded without pruning. Writes go through a temporary file and a rename, and every cache error falls back to evaluating from source. The fingerprint is Nix's own (`nix::flake_fingerprint`, the `fingerprint` field of `nix flake metadata --json`, which `LocalBuilder::source_fingerprint` returns): it covers the flake's source as Nix reads it (a Git repository's tracked files with uncommitted changes, including a relative `path:` input, or every file of a plain folder) and `flake.lock`. `lookup` takes it as an argument, and with `None` (no fingerprint from Nix, an `--override-input`, a remote flake reference) it never hits and never stores. Opening the cache deletes the `eval-cache.db` SQLite file earlier releases wrote. No C dependency, so crates that link `kix-lib` pick their own SQLite
- `mock.rs`: `MockBuilder` for tests without Nix

#### kix-bundle (`kix-bundle/src/`)

- `lib.rs`, `read.rs`, and `write.rs`: the format. The crate doc in `lib.rs` is the specification: format 3 (zstd's seekable format; frame 0 the `Header` with `format`, `version`, `kix_rev`, optional `receipt`, optional `warnings` (the build's `LibraryRecord`s, which `from_local` reads from the build's `kix-warnings.json`, outside the record's closure), and `files` as `[path, size, references]`; data frames; seek table), the record, index, and cluster derived from the references (`Role`), every manifest and the index parsed with `manifest_json`, as a result directory's are, the caps and refusals each with what it protects, and the threat model. `PathsChecked::read` (`read.rs`, used by the Kix Enterprise server) checks the container, every store path, the roles and closure, and parses only the record; `Bundle::read` (agent and CLI) also parses every manifest and returns the `StoreGraph` (`assemble` + `validate`), with `result_dir` `bundle:sha256:<sha>`; `OpenBundle::open` reads the seek table and header only (what `--deployed-bundle` matches records with). `BundleError` messages show the uploader's text through `kix::text::printable`. `Contents::write` (`write.rs`) writes a bundle, and `from_result_dir` gathers one from a result directory with `nix path-info`. Its tests (`tests.rs`) run on `tests/fixtures/`, and check that `kix::plan::fixtures::bundle_test`, the JSON copy of one fixture that `kix-lib`'s own tests read, is still the build that bundle holds.
- `file.rs`: bundles on disk. `write_build` (`kix bundle`, whose command in `kix-cli/src/commands/bundle.rs` only builds and names the file) reads its output back with `Bundle::read` and refuses it unless the graph equals the result directory's (`result_dir` aside). `read_build` reads the `--bundle` file (at most `MAX_STORED_BYTES`), opens each `--deployed-bundle` header (a format 1 one is set aside with a warning, any other error fails), and makes the `Build::carried` whose reader is `Bundle::read`, for plan, deploy, and graph. `BundleSource` is the bundle's private `CarriedBuild`: `deployed_build` re-reads and re-verifies the file on each call; `sops_files` gives the bundle's `Role::Other` files, and `cluster::secrets` checks each carried SOPS source once per plan (age recipients only, no repeated key, at most 8 MiB of keys and values with YAML aliases expanded) and decrypts it once per deploy; `provenance` is the header's receipt plus `source.bundle.kixRev`; `warnings` is the header's warnings.

#### manifest (`kix-core/src/manifest/`)

- `types.rs`: `ResourceId` (kind/namespace/name/group), `CLUSTER_SCOPED` constant. Used everywhere. The API group is part of the id, because two groups can serve one kind name (`Job` in `batch` and `batch.volcano.sh`). JSON leaves `group` out for the core group, so JSON written before the field existed reads as core-group objects `display_id()` and `Display` give `Kind.group/name@namespace` (no `.group` for the core group), so two ids never print alike. `manifest/kinds.rs` holds `GroupKind` (`ResourceId::group_kind()`, `GroupKind::of_manifest`) and the constants of the built-in kinds Kix has rules for (`kinds::DEPLOYMENT`, `kinds::JOB`, `kinds::CUSTOM_RESOURCE_DEFINITION`, ...): every rule about a built-in kind (readiness, `lifecycle::never_pruned`, recreate refusal, rerun, propagation policy, pod-spec lookup, Secret redaction and SOPS hydration, upgrade review) matches a `GroupKind` against them, so a custom resource that shares a name does not get the built-in rule. Kix's own kinds (`Activation`, `PackageInstance`) still match by kind, because records under a retired domain are Kix's too.
- `workload.rs`: `pod_spec(&Value)`: the one table of where a kind keeps its pod template (`spec` for a Pod, `spec.template.spec` for Deployment/StatefulSet/DaemonSet/ReplicaSet/Job, one level deeper for a CronJob). `kix list images`, the SBOM, and the topology preflight all read pod templates through it, so a kind added here is seen by all three
- `lifecycle.rs`: **the one classifier** for what a manifest is: `Lifecycle::{Desired, Marker, Record}` via `lifecycle_of(&Value)` / `lifecycle_of_live(&DynamicObject)`. Desired state is diffed, applied, and pruned; a Marker (PackageInstance with `kix.run/mode: import`) is never applied: the planner leaves it unchanged, revisions list it under `imports`, and the scheduler checks its target when something the deploy writes depends on it; a Record (the Activation) is applied once at the end of a deploy and only ever superseded, never pruned. `classify(GroupKind, mode)` decides by group and kind: Kix's `Activation` and `PackageInstance` (and `is_record_kind`, `is_package_instance_kind`, `is_package_instance`, `is_kix_internal_kind`) are those of Kix's API group or a retired Kix group (`legacy_domain::DOMAINS`, because validation runs before loading upgrades a retired group). Another group's kinds of those names are `Desired`, ordinary objects. `record_of()` finds the record in a set. `makes()` and `made_by()` are the one definition of the objects a build makes on the cluster (every manifest but a marker). Change detection (`apply.rs`) matches records like any other resource, so an unchanged build is still a `Skip` and the deploy short-circuits, but `Lifecycle::prunable()` keeps them out of the orphan set on both the store and live paths. Every former `kind == "Activation"` / `kix.run/mode == import` check (stamp, deploy, rollback, gc, export, health, readiness, graph, and the operator) reads this instead, and a unit test fails the build if a new comparison of the record kind appears anywhere else. Without this, the previous deploy's record, renamed by stamping on every deploy, reached change detection through the store-graph path and was reported as an orphan on every deploy (and `--prune` would have deleted it before finalize could supersede it)
- `diff/engine.rs`: `structural_diff(a, b)` → `Vec<Difference>` with JSON paths. Keyed-list-aware, and skips the spellings `diff/equivalence.rs` declares equal
- `diff/keyed_lists.rs`: defines which K8s arrays match by key (containers→name, ports→name, env→name, volumeMounts→mountPath, subjects→kind:name, volumeClaimTemplates→metadata.name); any other list whose items all have a unique non-empty `metadata.name`, or else `name`, matches by that name. Lists with no key (`engine.rs` `diff_content_arrays`) pair items with equal content wherever they sit, ignoring members equal to an absent field; if the leftovers sit at the same indexes on both sides, each pair of objects that shares a top-level scalar member with the same value (and each pair of scalars) is diffed in place; every other leftover is reported as removed at its old index and added at its new one
- `diff/equivalence.rs`: what the API server treats as the same: `null` and `[]` equal an absent field (`{}` does not, since `emptyDir: {}` and many CRD fields mean something), `SERVER_DEFAULTS` lists documented defaults that equal an absent or `null` field (`fieldRef.apiVersion: v1`; the `apiVersion`, `kind`, `spec.volumeMode`, and `status` the server adds to each `volumeClaimTemplates` entry; `volumeMounts[].readOnly: false`; probe `initialDelaySeconds`/`timeoutSeconds`/`periodSeconds`/`successThreshold`/`failureThreshold`), and members of `limits`, `requests`, `hard`, and `sizeLimit` compare as resource quantities by amount (`1` = `"1"`, `0.5` = `"500m"`). Matched against the path with list keys stripped. Applies to every comparison, build-to-build included
- `diff/display.rs`: `format_diffs()` renders differences as colored text
- `serialize.rs`: YAML/JSON output through `kix::yaml` (`strip_nulls` removes nulls and ONLY nulls before YAML: an empty map is content, such as `emptyDir: {}` or a CRD's `subresources: {status: {}}`, and `kix build`/`kix export` used to drop them), `load_manifests_from_dir()` for snapshot/export loading (every `.yaml` in the tree, PackageInstances included: they are Kix-managed objects like any other; ids come from the manifest content)
- `sent.rs`: `sent::of(&Value) -> Cow<Value>`, the manifest Kix sends for a built manifest: the built manifest without any retired note (`sent::is_retired_note`, applied through `strip_retired_notes`): the annotations in `sent::GRAPH_NOTES` (`kix.run/identity-hash`, `kix.run/depends-on`, `kix.run/package`, `kix.run/package-namespace`, `kix.run/lifecycle`, `kix.run/fixed-fields`), which describe one Kix cluster's graph, plus `kix.run/activations` and `kix.run/applied-hash`, each under Kix's domain or a retired one. An Activation record is returned as it is, because Kix reads its build hash annotation from the live record. This is the one list of notes Kix never sends, leaves out of every hash it stores (`hash::object_hash`, `fieldsv1::projection_hash`), and removes with the migration write. `hash.rs`: `object_hash(&Value)`, 32 hex digits of the SHA-256 of `sent::of` without retired notes, nulls removed, keys sorted, taken before secret values are filled in; a test pins it, because revisions store it. Every apply body goes through it (`apply::forced_manifest` and `apply::unforced_manifest` build them all, dry runs and the forced-write question included), and so does every comparison of a built manifest with a live object (`drift::conflicts`, `drift::held_by_other_clusters`, `origin::live_drift`, and the drift side of `origin::ThreeWay::label`). The scheduler, graph building, revisions, bundles, and the package index read the built manifest itself.
- `fixed.rs`: the `kix.run/fixed-fields` note the Kix library writes on an object whose kind has fixed fields (`kix/lib/core/kind-facts.nix`). `FixedFields::of(&Value)` parses it: the record's `version`, each field path with the hash of its value, `Owned` (`None`, `Kept`, or `Deleted`: what a replace does to the pods and claims the object owns) and `claims_unchanged`, and `loses_data`. `FixedFields::stored` gives the `Stored` record (version, path to hash, `losesData`) a revision keeps in `status.fixed`, and `changed_from(&Stored)` gives the `FixedChange` (fields, owned, loses data, claims unchanged) when the versions match and a field both record differs. A field only one side records is not a change. The change loses data when either record says `losesData` and the replace does not keep the owned claims.
- `hash.rs`: manifest normalization helpers (strip server metadata, Kix annotations, status, and nulls; Blake3 `content_hash`, `hash_value`, and `sort_keys`). The old build-vs-live machinery (`detect_drift`/`project_onto_shape`/`DriftStatus`) has been **deleted**, superseded by `fieldsv1.rs` + `drift.rs` (build-time hashes can't exact-match live objects: server zero-value omission, `stringData`→`data`, and quantity canonicalization). `strip_kix_annotations` stays in active use (export, applied-hash recipe)

#### pins (`kix/src/pins/`)

- `mod.rs`: reading and writing pin files. A pin file is JSON: an envelope `{version, managedBy, images, instances?}` (`deny_unknown_fields`). `images` maps a name to a pin; `instances` maps `<namespace>/<instance>` to option path to pin, and `PinKey` names an entry in either map (`PinFile::get`, `insert`, `remove`, `entries`; `PinFile::parse` reads text fetched from elsewhere, such as a forge). Version 1 has `images` only and version 2 adds `instances`; `render` writes version 1 whenever `instances` is empty, so a file without instance pins stays readable by a version 1 reader, and the reader refuses any other version, and version 1 with `instances`. Entries hold `{repository, tag, digest?, sourceRev?, promotedBy?, resolvedAt?, note?}`. JSON rather than Nix for a checkable reason: reading a Nix file means evaluating it, so reading a pin file would execute whatever it holds, and writing one requires escaping registry-supplied strings into a programming language. The eval cache fingerprints `.json` alongside `.nix`, `.yaml`, and `.yml` (`eval/cache.rs`), so nothing is lost by the choice. A bare map of pins is also accepted on read and is never treated as managed. Writing produces one canonical sorted form, which is why `PinFile::write` refuses a file that does not declare `managedBy` unless forced. `Pin` is `deny_unknown_fields`, matching the Nix reader, so a field Kix does not know is refused rather than silently dropped on the next write; `note` is the field for anything a person wants to say, carried through untouched and stripped by the Nix reader before it reaches the image option. Digests are validated as `sha256:` plus 64 hex characters on the way in

#### registry (`kix/src/registry/`)

- `reference.rs`: parsing `[registry/]repository[:tag][@digest]` with Docker's conventions: a leading segment is a registry only when it has a dot, a port, or is exactly `localhost`, and a bare Docker Hub name gains the `library/` prefix. `docker.io` maps to the `registry-1.docker.io` API host and to the historical `https://index.docker.io/v1/` credential key
- `credentials.rs`: the same places every container tool looks, in order: `KIX_REGISTRY_USERNAME`/`KIX_REGISTRY_PASSWORD`, a per-registry `credHelpers` entry, the general `credsStore` helper (`docker-credential-osxkeychain` and friends), then a literal `auths` entry. Anonymous is a valid outcome, not a failure
- `client.rs`: one question only: does this reference exist, and what is its manifest digest. Handles the bearer-token challenge, prefers index media types so a multi-architecture image resolves to its index digest (which is what a runtime resolves and what `crane digest` prints), and computes the digest from the response body rather than trusting the `Docker-Content-Digest` header, treating a disagreement between the two as an error. Reached only by `kix pin`: resolving a tag during a deploy is a non-goal

#### cluster (`kix/src/cluster/`)

- `apply/` (`mod.rs`, `ssa.rs`): Secret values: `apply_resource` sends every Secret, on a real apply and a dry run alike, through `string_data_as_data`, which writes `stringData` into `data` as base64 (`stringData` winning a key in both, as on the server). This is the one place Kix converts them. The server never stores `stringData`, so this way the cluster's field manager owns each `data.<key>`: a key removed from the build is removed from the cluster, `kix status` sees a changed value, and another manager's change to a key is a conflict (`conflict_error` gives a conflict on a Secret's `data` its own `ApplyError::SecretDataConflict`, `[K9044]`). A Secret an older Kix applied keeps owning `stringData.<key>` until Kix writes it again; `--reconcile` writes it. Ceded fields: a 409 on an object whose `kix.run/cede-fields` annotation covers every conflicting path (`without_ceded_conflicts`, paths parsed from the apiserver message, `[*]` matching any list element) is retried once without those fields, so an operator that rewrote them keeps them; any other conflict is still `ApplyError::Conflict`. `detect_changes()` (identity-hash set diff → `ChangeAction::Apply/Replace/Skip/Orphan`; `changed(manifest, Deployed, last_run_failed)` decides `Replace(_, ReplaceReason)` against `Apply` and is the one owner of "apply in place or replace": a Job under `kix.run/rerun` is `Replace(_, Rerun(LastRunFailed))` when the caller says its last run failed (`DeployPlan::rerun_failed`), `Replace(_, Rerun(Changed))` when its `kix.run/rerun-hash` (`keys::RERUN_HASH`, the library's `out.contentHash`) differs from the old or live value or there is none, and `Apply` otherwise; any other object is `Replace(_, FixedFields(FixedChange))` when `Deployed::Object { fixed, .. }` holds a hash its `kix.run/fixed-fields` note differs from (see "Fixed fields"), and `Apply` otherwise; the one planner passes it the live rerun hash and the stored fixed field hashes; an old or live object without `kix.run/identity-hash` is never an `Orphan`, since Kix only deletes what it stamped; a `Lifecycle::Record` on the old or live side is dropped before matching, so the previous deploy record can never be an orphan on any path, store-graph, live-reconstruction, or operator), `apply_resource()` (SSA via `kube`, under the run's cluster's field manager, which `KubeResources` holds; private to the library, called by the engine's `ops`; a conflict with another Kix cluster's manager is `ApplyError::KixClusterConflict`, which names that cluster and the fields), `keys::RERUN` / `wants_rerun()` (the `kix.run/rerun: on-change` opt-in the scheduler's rerun rule reads). New Services: when the read finds no object and the manifest is a Service that gets a cluster IP (`gets_cluster_ip`: not `clusterIP: None`, not `ExternalName`), a real apply first creates it with a POST under the cluster's field manager (`create_first`; after a 409 Kix takes over only an entry of its own create, which the client sends again when the answer is lost), then applies it as usual. The IP is allocated by whatever admits the create, and a vCluster virtual cluster gives the host's IP only to a Service created by POST: it deletes and recreates one that server-side apply created, which drops Kix's `Apply` entry. The POST leaves an `Update` entry that owns every field it set, under the name the API server made the create with (`vcluster` inside a virtual cluster). An apply would share those fields and never change a port or remove a field, so `own_create` first turns that entry into the cluster's `Apply` entry: a JSON patch that tests `resourceVersion`, read again and rebuilt up to `TAKEOVER_ATTEMPTS` times, then `ApplyError::CreateNotOwned`. A deploy that stops between the create and the apply leaves an `Update` entry under the cluster's own name and no `Apply` entry (`create_entry`), which the next real apply takes over the same way. A dry run cannot, so a plan that changes such a Service fails with `ApplyError::CreateUnfinished`, which says how to go on. Where the API server uses its own name, such an entry cannot be told from another writer's, and it stays. A later changed port is then refused by Kubernetes as a duplicate, and `ApplyError::PortsOwnedElsewhere` names the owner and says to delete the Service and deploy again. Dry runs never create, so the plan is unchanged. The SSA response echo is kept (not discarded): `apply_resource` computes the applied-content hash from it (`fieldsv1::applied_content_hash`), leaving out the fields the object cedes, and writes nothing more to the object, except as below for a new Service. It also returns the hash in `ApplyResult::applied_hash`. `KubeResources::apply_as` remembers it under the object's resource id and build hash (`revision::AppliedKey`, which `revision::applied` keys every map on, so a field of a revision entry that does not say which build was applied cannot drop a hash), and after the nodes the scheduler calls `DeployRecord::write_applied` through `Run::record_applied`, which is required (a run stopped by another failure still writes them best-effort in `abort_record` before it marks the record `Failed`): when it fails the run marks the record stopped and returns `DeployError::AppliedNotRecorded` before it tidies, releases, prunes, or finalizes, and the hashes not written stay in `KubeResources` for the next try (`give_back_applied`): `ActivationRecord` reads the cluster's revisions, records and head once (`keep::State::read`), and `revision::applied::pending` gives one `status.applied` merge patch per revision with new entries. Each applied object's hash goes to every kept revision (`keep::needed`) that names it with that build hash. A revision of the run's record that replaces the one the current record names for the same instance or the cluster level also takes the old revision's hash of each object both name that the run did not apply. A run that applied nothing writes nothing. A run with no record name (the operator's drift repair) writes the same way, without the carry-forward. A failed write is a `BestEffortFailed` event (`what: "applied hashes"`). That patch also runs under the cluster's field manager: leaving it unset records the write as manager `unknown` in managedFields and pollutes ownership-based drift attribution.  Passing `live = None` disables pruning: keeping a dead reference is recoverable, dropping a live one is not.  `baseline_manifests()` merges the old sides so prune can order orphans: see "Baseline" above. Both are pure over manifests, so nothing in the decision path reads the cluster
- `edges.rs`: `Edges`, the recorded dependency edges between named objects, by object: `of_build` (a build's `kix.run/depends-on` hashes resolved to names), `of_revisions` (the `needs` of format 2 revisions; an object several revisions name depends on what any of them says), `of_own_revisions` (the revisions of the records of the Kix cluster a `Tenancy` is read for, the one reader the planner's `Ledger::edges`, the operator, and gc use), `with_format_one_annotations` (the legacy step: an object only format 1 revisions name takes its edges from its manifest's annotation), `of_older_kix_notes` (the live notes, for records an older Kix wrote; gc's full scan only), and `or`. Each source also records the import markers it reads (a revision's `imports`, or a marker manifest): `import(rid)` gives the object a marker stands for, which `graph::controllers_of` lists as a custom resource's controller with no marker manifest at hand, `needs_through_imports(rid, holds)` passes an edge to a marker the manifest set does not hold on to what the marker needs (`graph::recorded_pairs`, so a prune with no build deletes a custom resource before the operator its CRD marker needs), and `imports_reached(rids)` gives the markers a set of objects needs, which the kept-orphans revision lists (`ops::record::write_kept_orphans`, and `RevisionSpec::with_imports_reached` for `kix gc`). `Prior`: the manifests and edges of every object earlier deploys made, which `scheduler::prune_order` orders and the kept-orphans revision copies `needs` from. A plan that read the cluster takes the edges from revisions even when the old build is on the machine, because a revision records the edges of the build it came from by name and some of the manifests are live objects; a plan made with `--offline` reads only builds and takes them from their annotations (`Prior::of_build`).
- `graph.rs`: `ResourceGraph` (petgraph DAG that borrows the manifests it orders, built from `dependency_pairs`: the recorded edges of an `edges::Edges` between manifests of the set, which `ResourceGraph::from_manifests` and `DeleteOrder::of_build` read from a build's `kix.run/depends-on` entries, plus three kinds of edge no reference records: from every workload to each RoleBinding or ClusterRoleBinding whose subjects include the ServiceAccount its pods run as, `default` when none is named (`grants`), and from every workload not on the host network to each NetworkPolicy, CiliumNetworkPolicy, or CiliumClusterwideNetworkPolicy whose pod selector matches its pod template labels (`selecting_policies`; an empty selector matches every pod, and Cilium's `k8s:`/`any:` label prefixes and `k8s:io.kubernetes.pod.namespace` are read, other sources match nothing), and from each object to each of those policy kinds whose `kix.run/operand-of` annotation names it (`operand_policies`, for pods created at runtime with no pod template in the set); an added edge whose target already depends on its source is left out). The library records no dependency from a network policy's `spec` (`core/resource.nix` `withoutSpecDependencies`), so a policy built from a workload's `out.selector` does not block this edge. The library cannot write these edges: the netpol plugin generates the API-server and external-ingress supplements and the namespace default deny after the workload is sealed, and a package may write its own policies. `DeleteOrder` orders by `removal_pairs`: those pairs plus an edge from each Validating or MutatingWebhookConfiguration to each Service of the set its webhooks call through `clientConfig.service`. That edge orders deletes only, because a configuration often has to exist before the pods behind its Service can start (external-secrets' cert-controller requires the configurations and writes the webhook's certificate). `DeleteOrder::propagation(rid)` is the one place the delete loops get their propagation policy: `Foreground` for an object whose kind names a controller (so the object stays until the blocking objects its controller made for it are gone, and the controller is kept until then), `Background` for every other object. `DeleteOrder` is what every delete loop walks (deploy's prune, gc, the operator's teardown): the objects to delete, with the dependencies of every manifest it was made from, so an edge through an object that stays still counts. `walk(limit, cancel, start, unfinished, report)` starts an object once every object to delete that depends on it is done, runs up to `limit` at a time (`FuturesUnordered`), and on an unfinished outcome calls `hold_back(stuck)`, which marks everything the stuck object depends on; a held object is reported as `Walked::HeldBack` instead of started. Since everything below a stuck object is held back, a chain waits on at most one delete that never finishes; stuck deletes wait side by side, `limit` at a time, so they cost about one budget per `limit` of them. Objects in a dependency cycle, or behind one, never become ready and are reported as `Walked::Cycle`; objects not started after a cancel as `Walked::NotStarted`. Import-aware: nodes with `kix.run/mode: import` render as dashed/gray in dot output, `(import)` suffix in tree, and `isImport` field in JSON
- `migrate.rs`: `detect_migration_pairs(new, old, old_instances)`, run by the planner and `kix diff`. An object's instance and lifecycle come from its stamped notes, which a build and an older Kix's live object carry, or else from `Instances::of_revisions` of the current record's instance revisions (`Baseline::instances`, `LiveSide::instances`), for a live object this Kix wrote. A removed object and an added one in the same instance of a `kix.run/lifecycle: stateful` package pair only when both may hold data (`may_hold_data`), a candidate of the same kind first. A renamed Job, ConfigMap, Secret, or NetworkPolicy is not a pair. That reads the library's `kix.run/holds-data` mark (`keys::HOLDS_DATA`) first. An object without one (chart output, or built by a Kix that wrote no mark) falls back to its storage fields (`volumeClaimTemplates`, `resources.requests.storage`, `capacity.storage`, `spec.storage`) and its API group, an unmarked custom resource counting as holding data. `data_held` gives the same answer in three values (`DataHeld::No`, `Yes`, and `NotDeclared` for the unmarked custom resource that declares no storage), which the lists of deletes show as `(holds data)` and `(may hold data: not declared)`. `judge_deletes` and `holding_data` add a fourth, `NotRead`, for an object with no manifest to judge. `data_outcome` says whether a delete keeps or deletes the data (`DataOutcome`). `replaces_losing_data` adds a pair for each object the plan replaces under its own name when the replace deletes the data it holds (`FixedChange::loses_data`), with `MigrationPair::replaced` naming the fields and the same object as source and target. `with_older_data` adds a pair for each object whose data version goes back, with `MigrationPair::older_data`. A pair stops the deploy until `--accept-migrations`.
- `stream.rs`: graph-streaming vocabulary: `Verdict`, `TransitionKind`, `NodeId`, `NodeDetail`, `NodeMeta`, `PlanNode`, `DeployEvent` (including `Stalled { idle, in_flight: Vec<InFlight { node, phase, since }>, aborting }` from the watchdog and `BestEffortFailed { what, message }` for checkpoint/stamp/finalize failures, and `FieldsNotKept { resource, fields }` when an apply succeeded but the server did not store some fields as sent), `Phase`, `InFlight`, `DeployObserver`, and `DeployResult`. The observer trait consumed by the CLI renderer, the non-interactive line/JSON observers, and the operator's tracing observer
- `scheduler/` (`mod.rs`, `plan.rs`, `node.rs`): **deploy engine**. `DeployPlan::from_graph_and_changes` (`plan.rs`) builds the plan from a `ResourceGraph` + `detect_changes` output, and fails with `readiness::MalformedMarker` on an import marker the library would not have written (see `readiness/`). An autoscaler does not wait for a scale target that this deploy does not change (`needs_only_existence`), because a target that lacks replicas may need the new autoscaler to become ready. The plan holds that dependency in `existence_edges`: the run still checks the target, and `--only` keeps its instance. A node whose readiness rule has `dependentsWaitFor: "existence"` releases its dependents early (`PlanNodeEntry::releases_dependents_early`): they run once it is applied (`Run::release`), its readiness wait starts once all of them are on the cluster (`Run::watch_released`, also while the run stops on another failure), and a failure found then cancels none of them. When one of them was not deployed, `close_out` reports a node it applied as not checked, and an unchanged one as unchanged. Its edges are ordinary ones for everything else. `run_deploy(cluster, plan, orphans, prior, prune, config, observer)` is the ready-queue scheduler, private to the library (callers reach it through `plan::CheckedPlan::run`, `plan::CheckedPlan::dry_run`, or `plan::live::LivePlan::run`, so it only runs a plan the library made; `run_scripted` (test-util) runs any plan against `ScriptedOps`): every node becomes eligible the moment its direct predecessors have emitted `Verdict::Ready`, concurrency bounded by `SchedulerConfig::concurrency` (default `CONCURRENCY=64`). **The engine task never awaits foreign I/O while nodes are in flight**: every node, every discovery refresh, and every checkpoint is a task spawned into one `JoinSet`, and the supervisor's only awaits are that set, the cancel token, and the watchdog. The first shape held node futures in a `FuturesUnordered` and awaited rediscovery inline, which parked every apply and hung a deploy for 35 minutes. **CRD barrier**: a CRD-like node (kind `CustomResourceDefinition`, or an import marker for one) does not promote its dependents until one discovery refresh that started after it completes; several CRDs finishing together share one refresh; a refresh that fails stops the run with `DeployError::DiscoveryFailed { partial }` (a stale view is a partial view); `KubeResources::rediscover` reads discovery once (`discover_available`) and merges it into the cache (`merge_discovery`), with no wait: each covered CRD's readiness (`readiness::crd_kind_served`) already waited, under its own deadline, until its kind was served, so a group version that answers 404 or is unavailable here belongs to something else and keeps its cached kinds. Only a refresh that fails outright stops the run. Failure policy halt-dependents / continue-siblings (default) or halt-on-first-failure under `OnErrorPolicy::Stop`. Cascade-cancels transitive dependents on failure, except under dry run, where a failed node's dependents are still tried (nothing a dry run writes persists, so `kix plan` reports every refusal). A spawned task that panics is `DeployError::Internal`, never a lost node. Cancel (caller or watchdog) is observed through `CancelToken::cancelled()` in the supervisor's `select!`; the reason travels on the token, so a watchdog abort reads "no progress for 600s: waiting on ..." rather than "cancelled". On cancel the supervisor aborts every task and keeps draining the `JoinSet`: a node that finished just before the cancel is still counted, an aborted one becomes `Cancelled`, and only then does the run return; a cancel that lands as the last node finishes is re-checked after the loop so nothing is pruned or finalized. Whatever stops a run (cancel, `OnErrorPolicy::Stop`, a failed refresh), every node without a verdict gets `Cancelled { External }` and counts in `cancelled`, so renderers never leave a row Pending under a `Stopped` footer and the counts add up to the plan. Every post-loop write is bounded too (begin, stamping, each prune delete request, final checkpoint, and finalize: 60s each), because the watchdog only watches nodes and the discovery refresh. `Run::prune` walks `prune_order`'s `graph::DeleteOrder` (the orphans, with the manifests and recorded edges of every object earlier deploys made, `edges::Prior`) through `DeleteOrder::walk`, `SchedulerConfig::concurrency` deletes at a time, and after each `Pruned::Deleted` or `Pruned::AlreadyDeleting` waits through `ResourceIo::wait_gone` with the run's `--timeout` as the idle budget, emitting a `Delete`/`Running`/`ReadinessProgress` event each time what the object waits for changes (the JSON log leaves those out, as for apply nodes). The delete node's `Ready` verdict is emitted only once the object is gone. A delete that fails or does not finish is a `Failed` verdict whose message starts with `[K2794]` (`readiness::stuck_message`: the finalizers, the wait, and the `kubectl patch` command that removes them, with what that gives up); it sets `orphans_left` so the record keeps naming the build, and `DeleteOrder::hold_back` keeps every orphan it depends on, each reported as `PruneKept`. A cancel during the prune counts every orphan not deleted as cancelled, and `stop_if_cancelled` then marks the record Failed and returns `DeployError::Cancelled`, as a cancel in the node phase does. Every object still on the cluster after its attempt (`Pruned::Kept` and `Changed` too) holds back what it depends on. The text comes from `readiness::stuck_message(rid, stuck)` (one short block per object: what holds it, and for each finalizer Kubernetes owns to guard an object in use, such as `kubernetes.io/pvc-protection`, what to do instead and no removal command), `stuck_explanation(DeletePath)` (the rest, attached once per run to the first stuck message; `DeletePath::Prune(Runner)` and `Replace(Runner)` take `Runner::Operator` when `SchedulerConfig::names_flags` is off), `held_back_reason`, and `cycle_reason`. The engine replaces only what the plan says (`apply_or_replace`, with the node's `ReplaceReason` from `replace_reason`, which reads the live object first and applies plainly when nothing is live). An apply that Kubernetes refuses, an immutable-field refusal included, fails the node. A fixed-field replace (`ReplaceReason::FixedFields`) deletes the object with the propagation its `FixedChange::owned` gives, waits, and creates it, and the node reports `NodeDetail::Replaced { fields, owned }`. Both replace paths (this one and the rerun rule below, which `wants_rerun` limits to Jobs) go through `replace()`, which refuses the kinds `lifecycle::never_pruned` protects (`recreate_refusal`): the node fails with an error naming the kind and what deleting it would take with it, and the user deletes it with kubectl if intended. **The rerun rule**: a manifest carrying `kix.run/rerun: on-change` (stamped by `kix.healthCheck` on probe Jobs) is never patched. `apply::changed` alone decides whether one runs again, and returns `ChangeAction::Replace(manifest, ReplaceReason::Rerun(RerunReason))`: `LastRunFailed` when the plan saw its last run fail, `New` when no build the cluster ran has it (`apply::Deployed::Nothing`; the plan does not list these as reruns, since the package plan shows them as added), else `Changed` when its own content changed. The planner tags it `TransitionKind::Replace` and keeps the manifest on `PlanNodeEntry::rerun` for every rerun Job; the executor calls `ResourceIo::get_live` first and applies plainly when nothing is live (first deploy, deleted by hand) or runs `ResourceIo::replace` with `Owned::Deleted` when something is (foreground delete, wait, create), reporting `NodeDetail::Rerun { reason }` with the reason's text ("changed since the last run", "the last run failed"). One whose identity hash moved but whose rerun hash did not (a namespace label, a dependency's change) is `Apply`: patched in place without running again. **The plan reads last runs, the engine does not decide them.** `DeployPlan::read_last_runs` (called by `CheckedPlan::read_last_runs`, which every command that runs a plan calls once it has a client, and by the operator's `LivePlan::read_last_runs` when it starts a Queued record) reads the live object of every rerun Job and every unchanged Job once, from one LIST per kind (`inventory::LiveObjects`, found through `discovery::find` by the id's group and kind; a connected plan passes the listing it already made to `DeployPlan::last_runs_from`), and `DeployPlan::rerun_failed` passes each rerun Job in a terminal failure (`classify_workload_terminal`) through `changed(.., last_run_failed = true)`, so it is `Replace` with reason "the last run failed" whatever the diff said, and the plan and the deploy log name that reason. A probe that failed against a degraded cluster runs again on the next deploy or rollback without a manual delete. The other failed unchanged Jobs land in `LastRuns::Read { failed }`. `CheckedPlan::start` is the one decision `kix deploy` and `kix rollback` take before the "nothing to apply" exit: no write, no orphan, no failed or unread Job, and a current record that already names this build (otherwise `Work::RecordOnly` starts a run that writes no object and makes the build's record current). `kix deploy --offline` takes it once it connects and has checked the cached baseline. The operator reads last runs only when it starts a Queued record: a resume of a Deploying record and the repair of an Active or Degraded one are retried (every 30 s for a repair), so on a degraded cluster they would delete and recreate the probe forever. There an unchanged failed rerun Job stays `Skip`; the Skip path reads the live object and reports it as `Verdict::Failed` without deleting it, so the gate stays red in the operator's status instead of reading as healthy; the operator still recreates a probe whose rerun hash changed. A finished Job stays on the cluster (the library refuses `ttlSecondsAfterFinished` on a Job), so a live diff sees an unchanged one as present and does not run it again; a later build that drops the Job prunes it. `wants_rerun` honours the annotation on Jobs only: a Deployment stuck on its progress deadline is "failed" to the classifier too, and deleting it would be an outage. Under dry run `replace` sends only the delete, with `dryRun=All`, records `DryRunOutcome::Replaced`, and reports `Created` without applying (the create would be answered against the live object, which Kubernetes refuses). **Every skipped Job reads its live object** (`plan::skip_reads_live`), not only rerun ones: a finished Job stays on the cluster, so without the read a bootstrap Job that exhausted its backoff would count as unchanged and healthy on every later deploy and reconcile. A plain Job in a terminal failure is reported `Verdict::Failed` (the message says to change an input or delete it with kubectl and deploy again) and never deleted; one that succeeded or is gone is unchanged and stamped like any Skip. One still running is unchanged at once, unless something in the deploy depends on it (`SchedulerState::is_checked`, which also covers a rerun Job): then `check_unchanged` waits for the run, and a run that fails in that wait gets the same next step from `job_next_step` (`node.rs`). The rerun hash covers the Job's own manifest only, including the `checksum/*` annotations on its pod template, so "changed" means the Job or something it names through a checksum changed. A package puts a checksum on the pod template for each input whose change must run the Job (the password Secret, the server, the webhook it checks). Opt-in by annotation, never by kind. Activation CR checkpointing batched every 16 terminal verdicts, one write in flight at most, running totals; the final checkpoint and finalize are awaited inline after the node phase under a 60s bound. Failures of best-effort writes (checkpoint, stamping unchanged resources, and finalize) are `DeployEvent::BestEffortFailed`, rendered by every observer, not `tracing::warn` lines. After a real apply or recreate, `execute_node` emits `DeployEvent::FieldsNotKept` when `ApplyResult::not_kept` (`cluster::kept::not_kept` of the manifest sent against the apply response) is not empty. It is a warning: the node goes on to readiness as usual. Every observer renders it (`warn:` in the interactive output, `warn>` in the line log, a `fields_not_kept` line in the JSON log, a `FieldsNotKept` Warning Event in the operator); a dry run leaves it to the plan's `not_kept`. A `Skip` node runs a task only when something in the deploy depends on it and `SchedulerConfig::check_unchanged` is set (the CLI always; the operator only for a new build, never during drift repair of a running one, which runs every requeue and would fail the record on every cycle for an unchanged object that never reports ready): `SchedulerState::new` walks from every node with a task (`Apply`, `Recreate`, and a `Skip` with a `rerun` manifest) to its predecessors and collects the `Skip` nodes it reaches, through other plain `Skip` nodes too (`checked_unchanged` in `plan.rs`). A skipped Job takes the Job path above, never the plain check below. For those, `check_unchanged` (`node.rs`) waits through `ResourceIo::wait_ready` with `applied_at = None` (a declared failure counts at once) and the objects `SchedulerState::inputs_changed` names in `Changes::changed`, under the normal timeout, so a Deployment that is restarting after a node reboot is waited for like after an apply and the watchdog prints its `waiting` line; a dry run and a kind `is_immediate_kind` lists read nothing (an Ingress counts as such a kind unless its manifest has a readable rule, `PlanNodeEntry::declares_readiness`), and an import marker waits on its target as usual. A failure is the readiness text plus a sentence saying this deploy did not change the object (`check_unchanged`), then the consequence, then the next step (`next_step_for_unchanged` in `mod.rs`: fix the object, or the import target of a marker, and deploy again, or, when this deploy changed something the object depends on, fix the object or the changed objects; `--on-error continue` only under `SchedulerConfig::names_flags`, which the CLI sets and the operator does not), so a deploy over an object an earlier deploy left broken fails on that object instead of on a dependent or not at all. An unchanged CRD never enters the CRD barrier: its kinds were served before the run began. The event stream is the same as before (`Running`, then `Ready` with `Applied(Unchanged)`, or `Failed`), so observers need no new case. **Changes flow down the graph.** When a node finishes ready having changed the cluster (`ApplyAction::Created` or `Configured`, or a `Rerun` or `Replaced` outcome), `Run::node_ready` marks its dependents through `SchedulerState::pass_on_changes`; a node that changed nothing marks them when it was itself marked, so the mark is transitive through unchanged nodes, including those that run no task. `admit_ready` hands `SchedulerState::inputs_changed`, the changed objects sorted by kind, namespace, and name, to `execute_node`, which passes them to `ResourceIo::wait_ready` as `Changes::changed` beside `applied_at`. A crash loop then waits for its restart instead of failing at once (see `readiness/`), so a Job in the same deploy that fixed its cause does not fail the deploy. When the check of an unchanged node fails, `check_unchanged` names those objects (`unchanged_sentence`) instead of saying an earlier deploy left the object broken. Every other `Skip` node, except a Job (see above), short-circuits without a task. Either way their rids are collected and stamped with the current activation in one concurrent pass once every node is terminal (an unchanged resource still belongs to this activation). A dry run (`ops::Cluster::dry_run`) is non-mutating: SSA and deletes go through `ops::DryRun` with `dryRun=All`, readiness short-circuits, and the run has no record, so begin, checkpoints, stamping, abort, and finalize never happen. The engine learns a run is dry from the `Cluster` alone. Also owns `OnErrorPolicy`, `PrunePolicy`. Neither is serialized: the plan document maps `PrunePolicy` to its own `PruneField` for `flags.prune` (`plan/document.rs`, `prune_field`), so the saved plan file format does not follow the scheduler. Tested without a cluster (`engine_tests`): the CRD barrier does not park running nodes, a failed refresh stops the run, a hung refresh is reported and aborted, a hung apply is reported then aborted on the 30/60/90/120 cadence, readiness heartbeats keep the watchdog quiet, cancel returns promptly with every task aborted and every node given a verdict, cancel during readiness never reaches prune or finalize, a hung checkpoint holds nothing, a hung stamp and a hung prune delete are bounded and reported, admission refills a freed slot at once, peak concurrency equals the cap, halt-on-first-failure finishes in-flight nodes and cancels the rest, a panicking task is fatal, gated applies complete only when released, a planned replace deletes and creates the object and reports the changed fields (and applies a missing one, and refuses a CRD), an immutable-field refusal is never answered with a replace, a rerun Job with a live object is recreated and without one is applied, a rerun Job applied in place is patched when its last run succeeded and recreated when it failed, a skipped rerun Job is recreated when the plan saw its last run fail, reported (never deleted) when the plan did not, and left alone (and stamped) when it succeeded, a recreate that reports the object still present fails the node with that message, an unchanged predecessor is checked before its dependent runs and fails the deploy on itself when it is broken (naming it, with the dependents cancelled), a running unchanged Job holds back its dependents and is not waited for when nothing depends on it or it has finished, the check walks through unchanged nodes and skips immediate kinds, dry runs, unchanged CRDs (no rediscovery), and plans with nothing to apply, every failure says how many dependents it left undeployed, an unchanged node's readiness wait receives the objects changed above it (through unchanged nodes) and none without one, an unchanged failure below a change names that change, and a `proptest` over random DAGs with random per-node outcomes (ok, slow, fail, hang, readiness fails, and readiness hangs) checks every node reaches exactly one terminal verdict, in dependency order (by log position), with counts a pure function of the case that add up to the plan. All under `#[tokio::test(start_paused = true)]` wrapped in a one-hour virtual timeout, so a parked engine fails at once
- `ops/`: **the engine's seams to the cluster**. Three crate-private traits (`async_trait`): `ResourceIo` is the plan's objects: per node `apply` (with the node's timeout, cancel token, and status callback: `KubeResources::apply` waits through `readiness::wait_gone` when `apply_resource` reports `ApplyError::BeingDeleted`, then creates the object, or fails with `StillBeingDeleted`, which the node follows with `stuck_explanation(DeletePath::Apply)`; `DryRun` previews it as `DryRunOutcome::BeingDeleted`), `get_live` (the live object or `None`, a read even under dry run), `replace`, and `wait_ready`; per run `rediscover`, `prune`, and `wait_gone` (`DryRun`'s returns `Gone` at once, because a dry-run delete removes nothing; `ScriptedOps::gone_behaviour` scripts it per object). `DeployRecord` is the run's Activation record as the engine writes it: `begin`, `checkpoint`, `write_applied` (the applied hashes, into revision status), `abort`, `before_prune`, `end_partial`, and `finalize`. `SecretHydrator` is `hydrate`. A run reaches them through one `ops::Cluster`, made only by `Cluster::new(KubeResources, RecordConfig, SopsSources)`, which builds the record on those same resources, or `Cluster::dry_run(DryRun)`, which has no record; which constructor made it is the one place a run is decided dry. Failures are typed (`RecordWriteError`, `ReadError`, `ReplaceError`, `StampError`, and `DeleteError`, sharing `NotDiscovered`, each with a test-util `Scripted(String)` for the fake) and render the text the engine's events carry. When the domain gate refuses mid-run, a run with a record to write fails its begin, checkpoint, abort, and finalize with `RecordWriteError::Domain`, so it does not finalize as if it had no record. The engine never sees an `ApiResource`. `ops/resources.rs::KubeResources` is the real `ResourceIo`: holds the `Client`, the shared discovery cache (`DiscoveryCache = Arc<RwLock<Vec<(ApiResource, Scope)>>>`, refreshes MERGE via `discovery::merge_discovery` because the aggregated discovery doc churns after CRD writes and can transiently omit unrelated groups), kind resolution with refresh-on-miss (`refresh_until_found`: up to five refreshes with backoff, under 4 s of waiting; each a targeted `discovery::discover_group` for the manifest's group, falling back to a full walk when the group fetch fails; `get_live` has no group and always walks in full; the full walk here is `discovery::discover_resources_once`, one pass that leaves out a group version answering 404, so an unrelated group does not add `DISCOVERY_SETTLE` to each attempt), the run's identity hash, field manager (`FieldManager`), and conflict handling, the objects that need the migration write (`Migrations`), and the prune guard. `replace(manifest, owned, timeout, cancel)` deletes with the propagation `replace_propagation(owned)` gives (`Owned::Deleted` and `Owned::None` are Foreground, so the wait for the object covers what it owns, such as a Deployment's pods; `Owned::Kept` is Orphan, which leaves them for the new object, and under which Kubernetes keeps a StatefulSet's claims whatever its retention policy says), treats a 404 on the delete as success (the object was already gone, which is what was wanted), takes the uid from the delete's answer, waits through `readiness::wait_gone` with the deploy's timeout, and if the object is still there returns `ReplaceError::StillExists` with the stuck-delete message instead of an apply that would fail with the same 422 and say nothing about why; a read error during the wait is `ReplaceError::WaitGone`, never "gone"; a create Kubernetes refuses after the delete is `ReplaceError::Create`, which says the old object is gone; before the delete it asks `check_new`, and a refusal is `ReplaceError::Checked` with nothing deleted; `DryRun`'s sends the delete with `dryRun=All`, asks the same `check_new`, and records `DryRunOutcome::Replaced` with the live object or the `Refusal`. The plan lists the object as not checked (`replaced_by_this_deploy`). `get_live` refreshes discovery on a kind miss, as `apply` does. `prune` treats 404 as success, which matters once a failed closure is folded in: much of it was never created, and pruning something already gone must not count as a failure and land the new record Degraded. `ops/record.rs::ActivationRecord` is the real `DeployRecord`, on `activation::Records` opened from the discovery cache at each write (the record CRD can arrive mid-run), configured by `RecordConfig { name, manifest, receipt, consumed_failed, kept_orphans, mark_failed_on_abort }`. `begin` CREATES the Activation record and marks it Deploying rather than waiting for it to come round as the plan's last node, so a run that stops part way leaves a record of what it was attempting. Its kind is always served, because taking the deploy lock installed it, so `KubeResources::records` spells the kind from Kix's constants instead of the discovery cache, which the deploy read before it took the lock. `begin` creates the record, then the revisions it names. A run with a record to write whose `begin` meets the domain gate's refusal stops before its first node (`DeployError::BeginFailed`: "Nothing was applied: the deployment record could not be started." and the refusal, which ends with what to do). `abort(reason)` marks the record `Failed` and is called from every early return in `run_deploy` below `begin` (cancel, halt-on-error, discovery failure, and task panic); exactly one of `abort` and `finalize` happens per run, and `mark_failed_on_abort` is false for the operator, whose model is resume-on-requeue. Each checkpoint writes one synthetic wave to `status.waves`: `Pending` during the run, and at the final checkpoint `Complete`, or `Failed` when any object failed. A checkpoint that 404s is not a failure: the Activation CR is a node of the plan and lands in the last wave, so every checkpoint on a cluster's first deploy precedes it. Checkpoint, abort, and finalize are bounded at 30s; `orphans_kept_from` reports what finalize wrote. `ops/sops.rs::SopsHydrator` runs `sops` on `spawn_blocking`. `ops/dry_run.rs::DryRun` wraps `KubeResources` and `SopsHydrator`, which `DryRun::new` makes itself: a `KubeResources` fixes at construction whether its writes persist, and only `DryRun` makes a dry-run one, so no path through it persists a write; every SSA and DELETE goes with `dryRun=All`, `apply` resolves kinds from the cache without refreshing, `rediscover` does nothing, and each object's answer (and each hydration refusal) goes in a `preview::Journal` (see "`kix plan`" above). `ops/scripted.rs::ScriptedOps` (`cfg(test)` or feature `test-util`) is the fake: every call is a `Behaviour` (`Now`, `After(duration)`, `Gate(latch)`, `Hang`, and `Panic`), readiness can `Heartbeat` to model a slow healthy rollout, `NodeScript::live` scripts what `get_live` answers and `NodeScript::recreate` what `replace` does, and it records a call log with virtual timestamps plus the peak number of concurrent applies. Nothing in it completes unless the script says so; a fake that answers on first poll cannot show a parked future. It implements all three traits, and `set_dry_run(true)` makes `Cluster::scripted` a dry run without a record.
- `secrets.rs`: SOPS hydration. For each Secret with `kix.run/sops-source` it checks the file's SHA-256 against `kix.run/sops-digest` before decrypting (a build without the annotation skips the check), runs the runtime's `sops`, and merges the values into `stringData`. A bundle's files must be encrypted to `age` only (`age_only_keys`), and a plan from a bundle gets placeholder values. A bundle from Kix 0.9 or earlier has no digest, and its decrypted values are checked against `kix.run/content-hash` instead. `cleartext` reads what `sops` leaves in clear text (the top-level keys and the shape of each value) and refuses a nested value (`[K6746]`) or a YAML file with keys outside its first document (`[K3761]`). `yaml_data_document` treats the first YAML document as the file, because `sops` reads its metadata and output from that document only. It reads every document through `UniqueKeys` (`GuardedDoc`, sharing one budget per file in the `SOPS_GUARD` thread-local) before it builds a value tree, refuses a later document with a key other than `sops`, and never takes a `sops` block from another document. `age_only_keys` and `cleartext` both use it. A local deploy runs it before `sops` asks for a key, `age_only_keys` refuses later keys on the bundle path, and `check_sops_files` runs it for `kix check` and also compares the keys with `kix.run/secret-keys` (`[K4586]` for a declared key with no value in the manifest and none in the file, skipped by `filled_elsewhere` for a service-account-token Secret or one whose `kix.run/cede-fields` names `data`, `binaryData`, or `stringData`, read with `apply::ceded_fields`).
- `preview.rs`: what a dry-run deploy's apiserver said per object: `DryRunAnswer`, `DryRunOutcome` (`Applied` with the `ApplyPreview`, `Replaced` and `BeingDeleted` with the live object, `Refused`, and `Pruned`), and `Refusal`, classified from the error status by `Refusal::of_status` (`conflict_owners` reads the managers and fields of a 409, keeping list keys with commas whole)
- `watchdog.rs`: **progress watchdog**. `Progress` is the shared record: last activity of any kind, and per in-flight node its `Phase` (hydrate, apply, readiness, plus `discovery` for the CRD barrier's refresh, tracked under the synthetic node `api-discovery` so a hung refresh is reported and aborted like a hung node) and when it began; readiness status callbacks count as activity, so a ten-minute StatefulSet rollout that reports every 2s is not a stall. `assess(policy, idle, in_flight, last_warned)` is the pure policy (quiet / warn / abort), unit-tested alone. `run` is the task: its own `interval` (`MissedTickBehavior::Delay`, so no catch-up ticks after the stall it is watching for), emits `DeployEvent::Stalled { idle, in_flight, aborting }` at `warn_after` (default 30s) and every `warn_after` after, and at `abort_after` (default 600s, `KIX_STALL_TIMEOUT` seconds, `0` never) cancels the run through the token with the reason. `describe()` renders the one line every observer prints: `no progress for 31s: waiting on Deployment/a@default (apply, 31s), ...`, longest-waiting first, capped at five. Separately from stalls, `Progress` keeps each in-flight node's last readiness message (`set_status`, from the scheduler's `on_status`) and the readiness budget (`set_readiness_budget`), and each tick `due_waits()` emits `DeployEvent::Waiting { node, phase, since, status, budget, holds, holds_total }` for every node whose wait is due a report (`wait_due`: at 10s, then 30s, 60s, 120s, then every 60s). `holds` and `holds_total` say what the wait holds up: the engine hands `Progress` the plan's edges and the nodes that run a task once (`set_plan`, in `Run::new`; a plain `Skip` node is left out even when the scheduler checks its live object, because the count means objects with something to deploy, while a `Skip` node carrying a rerun manifest is in), `emit` marks every node with a terminal verdict `finished`, and `holds()` names the slow node's direct dependents that are resources with work left (sorted by kind, namespace, and name) and counts every such resource behind it, walking through unchanged, finished, and synthetic nodes to reach them. The discovery refresh `set_stands_for` the CRDs it covers, so the `api-discovery` wait reports their dependents. `describe_wait()` renders it as `Service/web@app waiting: import target Service/web not found yet (30s of 180s); 6 objects wait for it: Deployment/foo-operator@foo, Foo/a@apps, Foo/b@apps, and 3 more` (singular `1 object waits for it`, no suffix when nothing waits). The TUI and the operator's Kubernetes events ignore it
- `cancel.rs`: `CancelToken`: `cancel()`, `cancel_with_reason()`, `is_cancelled()`, `reason()`, and awaitable `cancelled()` (backed by `tokio_util::sync::CancellationToken`) so the engine's supervisor can select on it while every node is in flight
- `readiness/` (`mod.rs`, `declared.rs`, `deletion.rs`, `identity.rs`, `imports.rs`, `terminal.rs`): `deletion.rs` owns when a deletion is done. `wait_gone(api, name, uid, budget, cancel, on_status)` reads the object until a read finds nothing or another uid (`Deletion::Gone`), counting a Namespace's `spec.finalizers` with its `metadata.finalizers` (`finalizers_of`), the budget passes without the object losing a finalizer or the total limit passes (`total_limit`: five minutes, or the budget when that is longer) (`Deletion::Stuck { elapsed, finalizers, controllers }`), or the cancel token fires; a failed read is an error, never "gone". `wait_gone` leaves `controllers` empty. The delete loops that walk a `graph::DeleteOrder` (deploy's and rollback's prune in `scheduler/mod.rs`, and `prune_guard::delete_in_order` for gc and the operator's teardown) fill it for an object whose kind names a controller: `DeleteOrder::controllers()` comes from the edges with the relation `controller` (a build's `controller:<hash>` entries of `kix.run/depends-on`, or a revision's `needs` entries with `as: controller`; the library writes one for each workload named as `controller` on `scope.mkCRD` or `scope.mkCRDRef`, and an import marker is resolved to the workload it imports). The loop reads each controller once the wait ends and records `ControllerState::{Ready, NotReady(reason), Missing, Unread(error)}` (`controller_state`; a workload with no ready pod is `NotReady` even when readiness counts it as ready because it is scaled to zero), and `stuck_message` prints one line for each. The delete before a replace, and the wait before an apply onto an object being deleted, read the same controllers from `DeployPlan::controllers` (`graph::controllers_of` over the build's manifests) through `scheduler::read_controller` once the wait ends (`node.rs`'s `deletion_unfinished`). Every stuck delete fails its node with `NodeDetail::DeletionUnfinished { elapsed, finalizers, controllers, message }`, which the JSON log writes as `deletion_unfinished` (`deploy_log::Detail::DeletionUnfinished`, controllers as `{resource, state, detail}`). While a prune delete waits, the watchdog holds it in flight in `Phase::Deletion` with its status and `--timeout` as the budget, so the line log prints `waiting>` lines for it and the JSON log `waiting` events with `phase: deletion`. Prune, gc, the operator's teardown, a replace, and an apply onto an object being deleted all call it. `deletion_reason(obj)` is the readiness rule for an object with a `deletionTimestamp`: `check_readiness` is false for it whatever its kind, `not_ready_reason` and `kix status` show what it waits for (Kubernetes' own finalizers get a few words of explanation), and `wait_for_ready` fails at once (`being_deleted`). `apply::apply_resource` does not apply onto it (`ApplyError::BeingDeleted`, which `KubeResources::apply` turns into a wait), and `decide::decide` plans an unchanged live object that is being deleted as a write. `expectations()` (`imports.rs`) reads `kix.run/expects` (`apiVersion|Kind|name` entries) and `wait_for_expectations()` polls each in the manifest's namespace (or at cluster scope) before `KubeResources::apply` patches; an object that never appears is `ApplyError::ExpectationUnmet`, naming the expectation and the reason. An import marker's target is looked up at the scope discovery reports for its kind (`kube::discovery::oneshot::pinned_kind`), so a cluster-scoped import (StorageClass, ClusterIssuer) is found; while discovery does not serve the kind, each poll asks again and reports that it waits for discovery. `wait_for_ready()` (`mod.rs`) polls per-kind conditions (Deployment replicas, CRD Established, Job succeeded, etc.). A Deployment or StatefulSet is ready once `status.availableReplicas` and `status.updatedReplicas` reach `spec.replicas` (and a Deployment runs no pod of an older revision), and a DaemonSet once `status.numberAvailable` and `status.updatedNumberScheduled` reach `status.desiredNumberScheduled` (`check_deployment_ready`, `check_daemonset_ready`). A pod counts as available once it has been ready for `spec.minReadySeconds`. With no `minReadySeconds`, a pod with no readiness or startup probe counts as soon as its containers start. While a workload that sets `minReadySeconds` has pods that are ready but not yet available (`pods_awaiting_availability`, ready minus available, both counted over every revision), `not_ready_reason` and `rollout_not_ready_reason` add `, <n> ready pods not yet available (minReadySeconds: <s>)` (`availability_note`), because its ready count alone is already met. Its status does not change while the pods wait, so `wait_for_ready` keeps the time it first saw each ready pod of the current revision (`ReadySince`) and starts the idle budget, which stays `--timeout`, only once the last of them is due to become available (that time plus `minReadySeconds`), so the budget does not run while ready pods wait out `minReadySeconds`. A timeout that started late says so. The hard ceiling rises by `minReadySeconds` (`min_ready_duration`), so a rollout can wait it out once. A Service of type `LoadBalancer` is ready once `status.loadBalancer.ingress` holds an address (`check_service_ready` in `declared.rs`); every other Service is ready on sight. `is_immediate_kind` therefore leaves Service out, and `is_immediate(kind, data)` answers for one object: the scheduler's apply path and `observe.rs` pass the manifest or live object, so a ClusterIP Service is still not read and `kix status` still gives it no readiness. A cluster whose `loadBalancer` role binding is `absent` refuses a `LoadBalancer` Service at build time (`checkLoadBalancer`), so the wait happens only where a load balancer is expected. While a Deployment, StatefulSet, or DaemonSet is not ready, the wait's message and `kix status` both come from `rollout_not_ready_reason` (`terminal.rs`) over the `RolloutPods` that `read_rollout_pods` read (the scan reads them once per poll; status calls `live_not_ready_reason`): how many of them are ready, and why the first one that is not ready waits (`pod_not_ready_reason`: the scheduler's `PodScheduled=False` message, a waiting container's reason, or a running container whose readiness probe has not passed). `not_ready_reason` has only the object, and while a Deployment still runs old pods it says that its ready count includes them. For a StatefulSet, `read_rollout_pods` lists all its pods in one request and `statefulset_held_pods` names, on every poll, each pod of another revision than `status.updateRevision` that is not ready, under `OrderedReady` pod management and the `RollingUpdate` strategy: the controller replaces no pod while one is not ready, so such a pod never moves on (the Kubernetes docs' forced rollback), and the message says to delete it with `kubectl delete pod` if it does not become ready. Kix never deletes the pod itself. A `[K1243]` timeout on a `LoadBalancer` Service names its `spec.loadBalancerClass` when it sets one (`load_balancer_advice` in `mod.rs`), because only a controller for that class serves it. An Ingress is ready as soon as it exists, unless it carries a `kix.run/readiness` rule that Kix wrote and this version reads (`has_declared_readiness`). `kix.expose` stamps `{"path":"/status/loadBalancer/ingress","present":true}` on one behind an `out.externalRouter`, and a timeout on it ends with `ingress_advice`. A CRD, managed or imported, is ready only once it is Established and discovery of its group serves its kind (`crd_kind_served`), so the scheduler's CRD barrier refresh finds the kind; a CRD that never gets there times out on the idle budget like any other node. A DaemonSet whose node selector matches no node (`desiredNumberScheduled: 0` with the generation observed) is complete, as `kubectl rollout status` has it. An `OnDelete` DaemonSet is ready once its available pods match the desired count; its updated count is not waited for, because the controller replaces a pod only when someone deletes it. `daemonset_pending_restart()` (`declared.rs`) returns how many pods still run the previous template, and `wait_for_ready()` then returns `ReadinessResult::ReadyPendingRestart { stale, message }` with the message `<n> pods still run the previous pod template, and the DaemonSet replaces a pod only when someone deletes it`. A ready custom resource whose declared `pendingRestart` state matches for the current spec returns the same with `stale: None` (`declared_pending_restart`, below); `stale` is `Some(n)` only for the DaemonSet. The scheduler reports it as `Verdict::Ready` with `NodeDetail::PendingRestart { stale, message }` (a rerun or replace outcome takes precedence). The pretty renderer prints `<label> ready, restart pending: <message>`, the line log the same after `<label>>`, and the TUI `restart pending`. The JSON log writes `{"pending_restart": {"stale": n, "message": ...}}` for the DaemonSet and `{"awaiting_restart": {"message": ...}}` for a custom resource, so `stale` keeps meaning pods. The message says why, so no renderer names the kind. The deploy's exit status is unchanged. How and when to delete the pods is the package's to document (mayastor's how-to restarts io-engine one node at a time after volume rebuilds finish). An image pull failure is terminal unless `classify_pull_error` (`terminal.rs`) reads the waiting message as `PullError::Transient` (a timeout, reset or refused connection, EOF, a DNS failure, a 5xx answer, or a rate limit, checked after the permanent phrases such as `not found`, `unauthorized`, and `invalid reference format`; an unknown message, and the bare back-off message of kubelets before 1.30, count as permanent). A transient pull keeps the wait going, `progress_fingerprint` (the readiness message, the object's whole status without its times unless it is a Pod, and its pods' states) counts `ErrImagePull` and `ImagePullBackOff` as one state so the kubelet's retries do not reset the idle timer, and a timeout during the retry ends with the pull error (`transient_pull_error`). `list_pods_for_workload` serializes the whole `DynamicObject` so failure messages carry the pod name. `scan_terminal` judges a Deployment, StatefulSet, or DaemonSet only once `rollout_observed` holds (`status.observedGeneration` has reached `metadata.generation`), because until then its status and pods describe the previous template. It then reads only the pods of the current revision: for a Deployment, the owned ReplicaSet whose template equals the Deployment's once `pod-template-hash` is removed (`current_replicaset`), since a restored template reuses an old ReplicaSet whose revision the controller raises later; for a StatefulSet, `status.updateRevision`; for a DaemonSet, the owned ControllerRevision with the highest `revision` (`current_daemonset_revision_hash`). While the current revision has no ReplicaSet or ControllerRevision yet, no pod is judged. When this deploy changed something the object depends on (`Changes::changed` is not empty), the wait keeps a `terminal::Restarts`: the `restartCount` of each init and regular container, by pod uid, of the first pods a scan reads, and nothing after that. A crash loop past the threshold whose count still equals the noted one is not terminal: `pod_evidence` returns it in `awaiting_restart` and records the container in `Restarts` as awaited, because the change may have fixed its cause and Kubernetes has not run the container since the wait noted its count. A crash after the count moved is terminal at once, and when the wait had seen that container waiting its message adds that Kubernetes restarted the container during this deploy and it crashed again. A pod or container the first read did not see, an image pull or container configuration error, and a Job failure count as usual. `Restarts` also notes the `lastTransitionTime` of a passed `ProgressDeadlineExceeded` at the first scan (`deadline_is_noted`). A deadline with that same time does not count, whatever state the pods are in; one that first appears, or transitions again, during the wait is terminal as usual. The first time a scan finds a crash loop waiting, the wait fixes when its restart is due, `MAX_CONTAINER_BACKOFF` (300 s, the kubelet's `MaxContainerBackOff`) later, and raises the hard ceiling once to that point plus the idle budget. While a crash loop waits, the idle budget starts only at that point, so one wait runs at most 300 s plus the idle budget longer than `HARD_CEILING`. A timeout after the extension says `no readiness progress for <n>s (timeout <b>s, after a 5-minute wait for the container to restart)`, with `<n>` counted from the last progress, and ends with `awaiting_restart_note`: Kubernetes has not restarted the containers since the wait noted their counts (at most `AWAITING_NAMED`, 3, are named and the rest counted), and for a workload other than a Job the `kubectl delete pod` command that replaces the named containers' pods at once. It names no `kix deploy` step, because the scheduler adds the next step for the runner. When the workload carries `kix.run/cloud-identity-env` (`identity.rs`, written by the library for a Deployment, StatefulSet, or DaemonSet whose pods use a ServiceAccount with a cloud identity), `scan_terminal` checks every pod of the current revision first: `classify_pod_identity` fails the workload with `TerminalReason::CloudIdentityNotApplied` when a container lacks one of the declared variables, or holds another value than the one declared, and the message ends with the mechanism's own `fix`. A container named in the pod annotation the declaration's `skip` names is not checked. When a container carries every variable of one of the declaration's `alternatives`, the message says the platform applied that mechanism instead and ends with the alternative's `fix`. When a container already sets a declared variable to another value, the message gives both values and advises removing the variable or listing the container in the `skip` annotation, because the platform does not replace a variable a container sets. Only `spec.containers` is checked. A pod's spec is final once the platform's webhook has admitted it, so one look decides. The check runs on `read_rollout_pods`'s pods. When the revision cannot be read (`RevisionPods::All`, so `RolloutPods::exact` is false), no pod is checked, because older pods may run an older identity. A terminal failure comes back as `ReadinessResult::Failed { message, output }`: on a Job-level hit (`backoffLimit` exceeded or a `Failed` condition) `scan_terminal` (`terminal.rs`) lists the Job's pods by the live object's `spec.selector` (the controller-uid selector) and `termination_output` collects each container's `state.terminated.message` (or `lastState`), which the kubelet fills from the log tail when the pod runs with `terminationMessagePolicy: FallbackToLogsOnError`. That is how a probe's `FAIL` lines reach the deploy output without a log API call: the last 20 lines (`TERMINATION_OUTPUT_LINES`), prefixed by container name only when several wrote something, with one leading line saying how many earlier lines were dropped. The scheduler carries them on `NodeDetail::ReadinessFailed { output, .. }`; the pretty renderer prints them dim under the failure line, the line log as `<label>>   | <line>`, the JSON log under `readiness_failed.output`, and the operator appends them to the Warning Event's note. `wait_for_import_target()` (`imports.rs`) handles PackageInstance import markers (`kix.run/mode: import`): parses `kix.run/import-kind/apiversion/name` annotations and polls the described resource. Scope is determined by kind: `CustomResourceDefinition` is cluster-scoped (and waits for `Established=True`), and everything else is namespaced and queried in the namespace named by `kix.run/import-namespace`, or else in the marker's own `metadata.namespace`. The library stamps that annotation only when `kix.mkImport { namespace; }` names another namespace than the instance's, such as `platform-dns` on GKE Autopilot, which lives in `gke-managed` and names `kube-system/kube-dns`. An annotation `kix.run/import-wait-for: existence`, from `kix.mkImport { waitFor = "existence"; }`, makes the target ready as soon as it exists (`existence_only`), so a Service with no ready endpoint does not hold the deploy. A CRD ref marker (an import marker with `kix.run/crd-kind`, from `scope.mkCRDRef` or `kix.mkImport { crds }`) gives its target the versions it declares in `kix.run/crd-served-versions`; once the CRD is Established, a declared version missing from `spec.versions` or not `served` ends the wait with `ImportMismatch`. The library stamps that annotation on every CRD ref marker, so `import_target_from_manifest` returns `Err(MalformedMarker)` for one that lists no versions (it never falls back to `kix.run/crd-version`, which is only the default version), and `DeployPlan::from_graph_and_changes` passes the error up: `kix deploy`, `kix rollback`, and the operator refuse the build before applying anything. Libraries before 29f76556 (2026-10-02) did not stamp it, so a rollback to such a build, or the operator on an Activation naming one, fails with a message to deploy a fresh build. A CRD import without `crd-kind` (`kix.mkImport { kind = "CustomResourceDefinition"; }`) is waited for with no version check. `Secret` imports with a `kix.run/import-secret-keys` annotation also verify every declared key is present in `data` before the marker is considered ready: missing keys produce `ReadinessResult::ImportMismatch { missing_keys, message }`, which `reconcile.rs` surfaces as `ReadinessFailed { missing_keys, .. }` so observers can render the exact missing keys as a structured line. Custom readiness conventions are DECLARED, not hardcoded: a CRD-owning package sets `readiness = { path; equals; }` or `readiness = { condition = { type; status; }; }` on its CRD builder, Kix stamps it on every CR built through the typed chain as the `kix.run/readiness` annotation (JSON `{"path": "/status/...", "equals": "..."}` or `{"condition": {"type": "...", "status": "..."}}`), and `declared_readiness`/`check_readiness` (`declared.rs`) evaluate it before any kind-based rule, on an object Kix wrote. `declared_rule` reads the annotation only when a `managedFields` entry names a Kix cluster's field manager, the test `partition_sweep` uses for what is Kix's: operators copy a custom resource's annotations onto the StatefulSets and Pods they make from it, and the rule names a status only the custom resource has, so a copy is judged by its kind's rule. The path form compares the value at the path with the string `equals`; a JSON boolean or number compares by its JSON text (`true` matches `"true"`, `3` matches `"3"`, and a float the operator writes as `1.0` matches only `"1.0"`), which is how CloudNativePG's Database and DatabaseRole gate on `status.applied`, and VictoriaMetrics operand CRs gate on `status.updateStatus == "operational"`; the `notEquals` path form is ready while the value is absent or anything else, which is how VictoriaMetrics configuration CRs (VMServiceScrape, VMRule, ...) settle when no VMAgent or VMAlert selects them and still fail on `failed`; the `present` path form is ready once the value exists and is not null or empty (`is_present`, which also decides whether a `LoadBalancer` Service has its address); the condition form is how StackGres clusters gate on `Bootstrapped=True`, Gateway API kinds on `Accepted`/`Programmed`, and Cilium policies on `Valid`; the `{"everyCondition": {"path", "type", "status"}}` form is ready when the list at `path` has at least one entry and the `conditions` of every entry hold the condition, which is how Envoy Gateway policies gate on `Accepted` in `status.ancestors`. Neither form takes a status older than the spec: a path rule is unmet while the observed generation is below `metadata.generation`, and a condition rule while the matched condition's own `observedGeneration` is, or the observed generation when the condition carries none (`observed_generation`, `generation_observed`); either value absent imposes no wait, so an operator that reports neither (CloudNativePG's Cluster) can read as ready from its previous status right after a spec change. The not-ready message then ends `, observed generation <n> of <m>`. The observed generation is `status.observedGeneration` unless the annotation's `"observedGeneration"` names another JSON pointer, or is `false` for a kind that reports none (`GenerationField::{Default, Declared, None}`). `observed_generation` returns `Observed::{At, Unreported, Missing}`: an absent default field is `Unreported` and imposes no wait, but an absent declared field is `Missing`, which keeps the resource unready while `metadata.generation` is set, and the message then ends `, no status.<field> yet`. Any other `"observedGeneration"` value (a string without a leading `/`, `true`, a number) makes `declared_readiness` return `None`, as a malformed ready rule does; the package that knows the operator declares this, because KubeVirt's VirtualMachine reports in `status.observedGeneration` the generation its running guest started from and in `status.desiredGeneration` the one virt-controller has processed. Every declared-readiness read of the generation goes through `observed_generation(data, field, condition)`: the three ready-rule arms of `check_readiness`, both arms of `declared_failure`, the three arms of `not_ready_reason`, `declared_pending_restart`, and `progress_fingerprint` (`terminal.rs`, through `status_observed_generation`). The built-in workload checks (Deployment, StatefulSet, DaemonSet) read `status.observedGeneration`, which Kubernetes defines for them. The annotation may also carry `"pendingRestart"` (`PendingRestartRule`): a condition (`{"condition": {"type", "status", "reason"?}, "hint"?}`) or path (`{"path", "equals", "hint"?, "message"?}`) state in which the controller has accepted the spec and the running workload keeps the previous one (KubeVirt's `RestartRequired=True`). `wait_for_ready` asks `declared_pending_restart(obj, applied_at)` only once `check_readiness` holds; a match whose generation is current (or, with no generation known, whose condition's `lastTransitionTime` is not before `applied_at`, as in `declared_failure`) returns `its controller set <state> (<condition message or quoted values>), so the running workload keeps the previous spec until it restarts. <hint>`, the hint defaulting to `Restart it to apply the change.`. A malformed `pendingRestart` is dropped, as a malformed `failed` entry is. A per-resource rule comes from `scope.mkCR crd { readiness = ...; }`, which replaces the kind's rule for that resource; the CLI sees only the stamped annotation. The annotation may also carry a `"failed"` list (`DeclaredReadiness { ready: ReadyRule, failed: Vec<FailedRule> }`): `{"condition": {"type", "status", "reason"?}}`, `{"anyCondition": {"path", "type", "status", "reason"?}, "hint"?}` (the condition in any entry of the list at `path`), or `{"path", "equals", "rejected"?, "hint"?, "message"?}` entries naming the states the controller does not leave on its own (Cilium `Valid=False`, a Velero Backup's `Failed`). `declared_failure(obj, kind, applied_at)` returns the first match for the current spec as `DeclaredFailure { message, confirmed }`. `applied_at` is when this deploy changed the object (`node.rs` takes `Utc::now()` before the apply and passes it when the action was `Created` or `Configured`, `None` otherwise, through `ResourceIo::wait_ready`). `confirmed` is true when the condition's (or status's) `observedGeneration` has reached `metadata.generation`, or, with no generation, when the condition's `lastTransitionTime` (rounded up to the next second, since controllers write it with second precision) is not before `applied_at`; a match for an older generation, or one that transitioned before the apply, is not reported at all. `wait_for_ready` feeds the result to a `FailureWatch` after `scan_terminal` and before the ready check: a confirmed match ends the wait at once as `ReadinessResult::Failed`, and an unconfirmed one (neither field, as on a phase path) only after it has held for `DECLARED_FAILURE_GRACE` (10 s), since right after an apply the status may still be the verdict on the previous spec. A condition entry, or a path entry with `rejected`, is a verdict on the spec: `its controller rejected it with <Type>=<Status> (<reason>): <message>. This will not fix itself, so Kix stopped waiting. Change this <Kind> in the package or cluster definition that creates it, then deploy again.` (`rejected_message`; the path form reports `status.phase=<value>` and quotes the values at the entry's `message` pointers, a list joined by `; `; an entry's `hint` replaces the last sentence). Any other path entry is a runtime outcome: `its controller set status.phase=<value> (<quoted>), a state it does not leave on its own, so Kix stopped waiting. <hint>`, falling back to `Find the cause in the object's status, fix it, then deploy again.` (`outcome_message`). A `failed` entry that does not parse is dropped on its own, and a library that predates the key writes none, so skew in either direction only makes the deploy wait as before. The `match` in `check_readiness` covers only kinds whose readiness Kubernetes itself defines; an operator's vocabulary never goes there. Malformed annotations fall through to kind rules (version skew ≠ unhealthy); note the un-annotated half of that skew: manifests built by a pre-declaration library have no annotation, and `check_generic_ready` counts a CR without a `Ready` or `Available` condition as ready, so a deploy does not wait for its operator. Rebuild such manifests rather than relying on the fallthrough. A generic-CR readiness timeout quotes the `Ready` and `Available` conditions it observed.
- `activation/` (`mod.rs`, `record.rs`, `retention.rs`): the deploy records (Activation CRs) and their lifecycle: phase-based model (Queued → Deploying → Active → Superseded). **`Records` is the one handle on them**, and a caller cannot hold one unchecked: `Records::open(client, discovery)` runs the domain gate (`legacy_domain::check_discovery`) and returns `OpenedRecords`, which only it makes from discovery: the records, or none when the cluster does not serve the Activation kind, so "no records" cannot be mistaken for a refused gate; `open_installed` makes a missing kind an `OpenError::NotInstalled`. Reads take the Kix cluster by its `kix.run/cluster` label: `active` (Active or Degraded), `stopped` (Failed and Partial), `deploying`, `queued` (the operator's: phase-less or Queued with `spec.source`), `superseded` (every one, for retention), `rollback_targets` (`superseded` filtered by `Record::was_ever_current`), and `receipt`; plus `get(name)`, and `identity_hash_of(name)`. Writes: `begin_deploy` (clears `status.partial` and returns its `only` list), `record_waves`, `fail_deploy`, `end_partial` (a deploy with `--only`: `Partial` with `status.partial = { only, at }`, unless the record is current), `finalize_deploy`, `supersede`, `requeue` (all clear `status.partial`), `retire` (delete only if uid and resourceVersion are unchanged, as the apiserver's delete preconditions; a record built without a deploy has both empty, so the apiserver refuses it), `clear_orphans_kept_from`, and for operator mode `submit`, `write_receipt`, `set_finalizers`, and the operator's `watcher`. All status writes use `patch_status` (status subresource). Reads return `Record` (`record.rs`), one typed view (`Record::of(&DynamicObject)`: phase, identity hash, built-via, deployed-at, previous activation, failure reason and time, `status.partial` (`PartialDeploy`), creation time, whether the operator drives it, `orphansKeptFrom`, wave progress, whether it is being deleted, and uid and resourceVersion, which are empty for a record built without a deploy). Every failure is a `RecordsError`, which names the operation and the record. `status.orphansKeptFrom` (`KeptOrphanSource`, `KeptOrphans`) names the builds whose orphans the finalizing deploy kept. `status.packageIndex` (`eval::package_index::RecordPackageIndex`, read into `Record::package_index`) is the build's package index, written by `begin_deploy` in a second status patch from `RecordConfig::package_index` (the CLI's `CheckedPlan` computes it from the new build, `CheckedPlan::package_index`). `kix deploy --operator` and `kix rollback --operator` write it through `Records::write_package_index` when they submit the record, because the operator holds no build graph: `{ "format": 1, "packages": { "<ns>/<instance>": { "instance": <PackageInstance identity hash>, "resources": [<identity hashes>] } }, "clusterLevel": [<identity hashes>], "names": { "<identity hash>": [<kind>, <namespace or "">, <name>] }, "groups": { "<identity hash>": <API group> } }`. `names` (`ObjectName`, from 0.10) lets `kix status` name a missing object on a machine without the build; older readers skip it, and a record without it is named from the local store. `groups` gives the API group of each named object outside the core group, in its own field so that readers which do not know it still read `names`; an index without it names every object in the core group. About 35 bytes an object without names and some 115 with them. An index over `package_index::MAX_BYTES` (150 KiB; every record listing reads up to 50 indexes) is written without its names (`RecordPackageIndex::without_names`, some 1,200 objects with names, 3,600 without), and not at all when still too large; a failed write only warns, because the index is never the only source. A reader skips an index whose `format` it does not know. `status.previousActivation` links activations for rollback. `record_waves()` accepts accumulated wave records to avoid GET-before-PATCH round-trips. Full phase model is `Queued → Deploying → Active|Degraded|Failed|Partial → Superseded`. `PHASE_FAILED` and `PHASE_PARTIAL` are terminal and deliberately NOT matched by `active`: a half-applied closure is not the cluster's current state, and diffing against it would read every object only the Active closure has as an orphan, which `--prune` would then delete. `current_record()` (also `kix diff`'s, over live objects) makes `active` deterministic when a cluster holds two current records (newest `deployed-at`, ties on name) instead of taking whichever the apiserver listed first. `phase_on_begin()` leaves an Active record alone, so re-deploying the closure that is already current cannot demote it and then die leaving no current record at all; `phase_on_abort()` only fails a record this run marked Deploying. `fail_deploy()` writes the phase and `status.failure.{reason,at}`. `finalize_deploy()` takes `consumed_failed` and supersedes those records, skipping the one being finalized so a retry of a failed closure still lands Active. `Record::retention_time()` falls back to `Record::stopped_at()` (`status.failure.at`, else `status.partial.at`, which also orders `stopped`) then `creationTimestamp`, so a record superseded out of `Failed` is retired by when it failed, not as `UnknownAge`. Retention itself (`RetentionPolicy`, `retire_plan`, in `retention.rs`) is pure; its floor counts only records that were ever current, a record that never finished a deploy is judged by age, and the cap holds for everything kept, retiring the oldest never-finished records first; its wording (`humanize`, the reasons) is `commands/gc/`'s (`render.rs`). `records_exist` (one LIST, no discovery) is outside `Records`: it only decides how a command-line argument is read
- `snapshot.rs`: the state file `kix snapshot` writes beside its YAML files (`STATE_FILE`, `kix-snapshot.json`, `FORMAT` 1; a newer format is refused). `Snapshot::of` holds `Tenancy::saved()` (heads, every record, and the listed revisions, which `Revision`, `ReadError`, and `Listed` serialize for) and every swept object as `owned_view::Observed::redacted()`: the served object with `managedFields`, each Secret `data` value replaced by `LIVE_VALUE_NOT_SHOWN`, each value `hide_unbuilt` covers that Kix did not apply replaced the same way, `stringData` and `last-applied-configuration` removed, and the applied hash computed before the redaction. `Snapshot::read` puts `kind`/`apiVersion` back into each object's data, as a sweep has them; `tenancy()` and `observed()` give `kix diff` what `live_side` takes.
- `data_version.rs`: the version of the software an object's data belongs to (`kix.run/data-version`), and the comparison that finds a build that takes it back (`OlderDataVersion::of`).
- `stops.rs`: required stops (`CLAUDE.md`, Versioning and breaking changes). `REQUIRED_STOPS` lists the releases every cluster must deploy before it moves past their minor, and the release skill adds to it. `check(last, running, stops)` takes a `LastWrite` and the running Kix. `LastWrite::of(writer, active)` reads the head's `status.writer` (`cluster/head/`) when the head names one, else the Active record's receipt (`Record::deployed_with`); the commit comes from the record's receipt (`Record::deployed_from`) when that record is the writer's version. It returns `Refusal::SkippedStop` when the write would skip a stop, and `Refusal::OlderKix` (from `older_kix`) when a newer minor of Kix wrote last. A missing version, or one that does not parse, passes. `kix plan` and `kix plan --read-only` call `older_kix` and print a warning instead. `kix deploy`, `kix rollback`, and `kix gc` render the refusal and exit 1 (`kix-cli/src/commands/deploy/stops.rs`, `Writer::Gc` with no `KIX_ALLOW_DOWNGRADE` way around). The operator fails the Queued record with it before it supersedes anything, and emits a `RequiredStopSkipped` or `OlderKix` event (`Refusal::event_reason`).
- `head/` (`mod.rs`, `lock.rs`, `guard.rs`, `crd.rs`): the `ActivationHead` and the deploy lock (doc 175 part 1). It is the only code that writes the head; see "Deploy lock" above.
- `tenancy.rs`: which Kix cluster each record, and so each object, belongs to: `Tenancy` (from every record's `kix.run/cluster` label; each Kix cluster is read from its own `Source`: `Revisions` when its head names a current record with a readable map and no older Kix deployed after it (`older_kix_deployed_after`), then an object belongs to the records whose needed revisions name it; otherwise `Records`, as an older Kix wrote it: a record's hash and the builds it lists under `status.orphansKeptFrom` belong to its cluster, and kept builds are never another cluster's current build; `pending_records_of` names this cluster's records that are neither current nor Superseded, Queued, Deploying, Failed, or Partial, that an object names), `named_hashes` (the record hashes an object names), and `read(&OpenedRecords, cluster)`, one unfiltered LIST of the records through `Records`, plus a LIST of every head and, when any record has a map, of every revision; what it cannot read becomes a `Problem`, on which commands that delete refuse and commands that only read report and continue. Every reader of a tenancy, `inventory::sweep_managed`, `inventory::split_shared_orphans_live`, `inventory::split_held_live`, and `PruneGuard::new`, takes the `OpenedRecords` that `Records::open` returned, so the domain gate has run, and `KubeResources::prune` refuses when the gate does: on an unmigrated cluster no record would be found and every object would read as this cluster's. `fetch` and `prune_guard` read it, and `activation` imports none of the three
- `recorded.rs`: the public reader for programs that link `kix-lib`, such as a fleet collector: what a Kix cluster's own records say about each live object. `RecordedObjects::of(&Tenancy, &[Observed])` gives each object a cluster's records name a `Recorded`. `hash` is the hash of the revision whose applied hash matches what the object holds, else the one hash the records other than the kept orphans agree on, else `None` (also for `REBUILT`). `slot` (an instance's carries its lifecycle; `KeptOrphans` when only the kept-orphans revision names the object) and `needs` (through `Edges::needs_through_imports`) come from the revision that decided `hash`, or the current record's when `hash` is `None`. `records` lists the identity hashes of the records that name the object with that hash, or every record that names it when `hash` is `None`. `applied` comes from `AppliedHashes::for_observed`. A Superseded record takes no part, as in `AppliedHashes::of`. `get(obj)` looks one up, `drift(observed)` runs `drift::check_observed` with it, and `incomplete()` lists the `Incomplete` reasons an object may lack an entry or be stale: the tenancy's own `Problem`s (read before the conversion, which would drop a lost format 1 revision), a conversion refusal, a tenancy read for no cluster, and records an older Kix left Queued or Deploying. A record with no map or a format 1 map is first converted in memory with `revision::convert::in_memory` (the conversion `convert::plan` writes, with no size limit since nothing is stored, and no build) and `Tenancy::with_conversion`, so a cluster an older Kix deployed last and a cluster on format 1 are read by the conversion's rules. A revision's import markers, Activation records, and Kix's own CRDs get no entry.
- `saved.rs`: `SavedObjects`, objects saved from a cluster (`kubectl get -o json|yaml`: a `List`, one object, or YAML documents; files, folders, `-`), for `kix status --from-objects`. `client()` is a `kube::Client` over a `tower::service_fn`, a read-only API server in the process: GET and LIST of the kinds the objects hold plus Kix's four kinds, aggregated discovery only, label selectors with every term Kubernetes has, `fieldSelector` on `metadata.name`/`metadata.namespace`, 405 for writes, 404 for `/version`. A LIST gives every saved object of the kind, so the CLI marks the discovery `Discovery::partial`. Each object is held as compact JSON text beside the fields a request selects by (`Saved`), because parsed objects take several times the memory of their text. A JSON `List` is parsed one item at a time (`add_json_list`); YAML and any other JSON is read whole (`add_text`). `cli/kix/tests/saved_objects_memory.rs` bounds the memory. `read` refuses objects without `apiVersion`/`kind` and a set in which no object has `managedFields` (kubectl strips them without `--show-managed-fields`). Tests in `saved_tests.rs`, including that a saved `List` of a `FakeApi`'s objects observes the same as the `FakeApi`.
- `session.rs`: **Sessions**, the one place that reads a kubeconfig or builds a client. `Session` holds the client and the `binding::Connection` that names where it connects, both made from one `Kubeconfig::read` (`configure`): a `--context` reads that context, and without one the current context loads, or the in-cluster service account when no kubeconfig loads (described as the current context, as before), as `Config::infer` would fall back. `LazySession` is the CLI's: `CommandContext::session()` hands every caller in one command a clone, `get()` opens it on first use, and `get_announced(f)` calls `f` with the `Connection` after the kubeconfig read and before the probe, so `Connecting to ...` prints before a connection that fails; a failed open is not kept and the next caller tries again. `Session::for_operator` is the operator's, made once in `main` with `Config::infer` and no probe, its `Connection` always `InCluster`. Both refuse an API server older than `kubernetes_version::MINIMUM` (1.30) once, when the session opens (`session::require_supported`, `[K7858]`): `Session::open` takes the version from the probe's `/version` answer, or reads `/version` itself when `KIX_PREFLIGHT=0`, and `for_operator` reads it. A `/version` Kix cannot read lets the session open, and discovery refuses a server without aggregated discovery with the same `kubernetes_version::Unsupported`. The library refuses a cluster whose `k8sVersion` is older at build time with the same id, reading `minimum` from `kix/lib/core/kubernetes.nix`; the test `the_library_and_the_cli_agree_on_the_minimum` checks that file against `MINIMUM`. `kix`, `kix-cli`, and `kix-operator` each have a `clippy.toml` that bans kube's `Client::new`, `Client::try_default`, `ClientBuilder::new`, the `Config` constructors, and `Kubeconfig::read`, `read_from`, and `from_env` outside this module; `fake_api.rs` (a test double), `head/guard.rs` (which wraps the session's client), and the client tests allow it at the call
- `client.rs`: **the apiserver transport policy**, applied once so every call site inherits it. `build_client` is private to `cluster/`: only `session.rs` calls it (see "Sessions"). The library does not read the transport policy from the environment. Only the binaries call `ResiliencePolicy::from_env()`, in the operator's `main` and in `CommandContext::new`. `build_client(config, policy, program)` sends `<program>/<version>` as the User-Agent (`kix` from the CLI, `kix-operator` from the operator), turns off kube's own retry layer (`Config::default_retry`, which would repeat each attempt up to 15 times beneath this one) and wraps kube's tower stack in `ResilienceLayer`: retries (429 for every method with `Retry-After` honoured; 5xx and connection loss for idempotent methods only, so a POST is retried only when the connection never opened; a dry run (`dryRun=All`, `is_dry_run_uri`) is not retried after a 500, which is how the apiserver reports an unreachable admission webhook, while 429 and 502-504 still are), exponential backoff with equal jitter under a total budget, and a per-attempt deadline for non-watch requests. Watches bypass the deadline. The workspace turns on kube's `gzip` feature, so every request except a watch sends `Accept-Encoding: gzip` (kube sends `identity` on a watch, because its decoder reads only the first gzip member of a stream), and the decompression layer that `ClientBuilder::try_from` adds sits beneath `ResilienceLayer`. A kubeconfig cluster with `disable-compression: true` turns it off, and so does `KIX_API_COMPRESSION=0` (`ResiliencePolicy::compression`), which is the operator's only switch when it has no kubeconfig. It deliberately holds **no** in-flight cap: the first version did, and a permit held inside a future that the scheduler had parked (its `FuturesUnordered` is not polled while it awaits CRD rediscovery inline) deadlocked `kix deploy` with every thread idle, and no deadline can fire in a future nobody polls. Burst control lives in the sweep instead. When the budget is spent the last response or error is returned unchanged, so callers see the same `kube::Error` they always did. `decide()` is the pure policy, unit-tested against a scripted fake service. Knobs: `ResiliencePolicy` (defaults sized to outlast a webhook pod restart) with env overrides `KIX_RETRY_ATTEMPTS`, `KIX_REQUEST_TIMEOUT`, `KIX_CONNECT_TIMEOUT`, `KIX_PREFLIGHT`, and `KIX_API_COMPRESSION`. A request carrying the `FirstContact` extension (`mark_first_contact`) gets one attempt and no deadline of its own: that is the probe `Session::open` runs. Persistence is what carries a deploy through an apiserver restart, but a cluster that is not there will not become there, and seven attempts over a 60s budget only delay the error (a refused port: ~18s with the retries, 0.1s without). It is an extension on the real client's request rather than a second client from a second policy, because a second client means a second connection pool: the probe would pay its own TLS handshake and throw the connection away, measured at ~0.6s against stage1 and stage2 on every cluster command. `decide()` is left untouched by this; `run()` short-circuits, so the pure policy does not grow a special case. The old per-patch retry loop in `apply.rs` is gone; it was one file's private copy of this
- `errors.rs`: `FailureClass` + `classify(&kube::Error)` / `classify_status(code)`: the one table that says what an apiserver failure means (rate-limited, unavailable, server error, transport, timeout, unauthorized, forbidden, not found, conflict, and invalid). Every site that used to compare `resp.code` by hand (apply conflicts, the sweep's 403, and readiness 404) reads this instead, and the transport layer uses the same table to pick what to retry. `FetchError` (what a failed read of the cluster returns) and `RequestTimeout` (the per-attempt deadline error `client.rs` raises) live here too
- `topology.rs`: the topology label preflight behind `kix deploy` (see `commands/deploy/`): `topology_keys(manifests)` collects every `topologyKey` from `topologySpreadConstraints` and pod (anti-)affinity across every pod template `manifest::workload::pod_spec` knows, split into hard (`DoNotSchedule`, `requiredDuringScheduling`) and soft uses; `list_nodes(client)` is one LIST of Nodes reduced to name, labels, cordon, and taints (`NodeLabels::placeable()` is false for a cordoned node or one with a `NoSchedule`/`NoExecute` taint, matching what `nodeTaintsPolicy: Honor` excludes, so kind's control plane lacking a zone label is not a finding), 403 is `NodesOutcome::Forbidden`; `assess(keys, nodes)` returns a `Finding` per hard key that any placeable node lacks and per soft key that no placeable node carries, and `Finding::describe()` is the one plain-language line. `assess_replica_fit(manifests, nodes)` returns a `ReplicaOverflow` per Deployment or StatefulSet and `DoNotSchedule` spread whose integer `spec.replicas` exceeds `maxSkew` times the distinct key values on the nodes the pod can use: its `nodeSelector` and required node affinity (`In`, `NotIn`, `Exists`, `DoesNotExist`; a term with `matchFields`, `Gt`, or `Lt` skips the workload) admit them, and its tolerations cover their `NoSchedule`/`NoExecute` taints. A cordon and `node.kubernetes.io/` taints do not remove a node, since they are passing states. `enforced` is true when the constraint's `minDomains` exceeds that count, which makes `maxSkew` a cap on each domain; without it the replicas share a domain today, and the line says how many would stay Pending under that cap. When a workload has an enforced limit on `kubernetes.io/hostname` (or a label that names each node) and another enforced limit (a zone), `combined_limit` sums, over the zones, the smaller of the zone's `maxSkew` and the node `maxSkew` times the zone's usable nodes; when the replicas exceed that, one `ReplicaOverflow` with `host: Some(HostLimit)` replaces the per-constraint ones. A constraint with a missing or empty `labelSelector` (`selects_nothing`) selects no pods in the scheduler, so neither check reads it. `assess_shared_domains(manifests, nodes, pods)` reads each Deployment's and StatefulSet's `DoNotSchedule` constraints whose `minDomains` exceeds the cluster's domain count and that set no `matchLabelKeys` (those count only the new revision's pods), takes the live pods of its namespace that the constraint's `labelSelector` matches, groups them by their node's value of the key (a Pending pod by the node its node-bound volume pins, `LivePod::node_in`), and returns a `SharedDomain` for each group above `maxSkew` that holds a node-bound pod: a `hostPath` volume, or a PersistentVolumeClaim (`BoundClaim`) whose PersistentVolume is `local` or `hostPath`, or whose required node affinity pins every term to one value of a hostname label (`host_keys(nodes)`: `kubernetes.io/hostname` and any node label that two or more nodes carry with a different value on each, such as `openebs.io/nodeid`) or of `metadata.name` (`volume_pin`); affinity on a zone alone is not node-bound. `SharedDomain::describe()` gives the move advice by controller kind: a StatefulSet re-creates its claims from `volumeClaimTemplates`, a Deployment does not. `list_live_pods(client, namespaces, host_keys)` LISTs pods and PersistentVolumeClaims per namespace and PersistentVolumes once, and skips terminating and finished pods (`PodsOutcome`). Pure apart from the LISTs, unit-tested without a cluster
- `discovery.rs`: discovery reads the aggregated discovery document (`apidiscovery.k8s.io/v2`) from `/api` and `/apis`, two requests in parallel, and nothing else. A server that answers with the plain `APIVersions`/`APIGroupList` is refused with `kubernetes_version::Unsupported::NoAggregatedDiscovery` (`[K7858]`), the same refusal the session gives a server older than `kubernetes_version::MINIMUM` (1.30). The document lists each group's versions in order of preference; every served version is kept, and the first version to serve a kind wins per group, because `recommended_resources()` alone hid all v1beta1 kinds of a group once a v1 kind joined it, e.g. operator.victoriametrics.com. The result is a `Discovery`: the resources (it derefs to `[(ApiResource, Scope)]`) and `unavailable`, the group versions the document marks `Stale` (an APIService that cannot reach its backend). `discover_resources()` is strict: it refuses with `FetchError::ApiUnavailable`. `discover_available()` and `discover_groups()` are lenient: they name the unavailable group versions and go on, except Kix's own group or a retired one (`require_kix_groups`), since without it the records would read as not installed. `discover_groups()` reads only `/api` for the core group and only `/apis` for the others; it backs refresh-on-miss (`KubeResources::refresh_until_found`), `lookup_kind()`, and the CRD readiness probe (`readiness::crd_kind_served`). `discover_kix_groups()` discovers only Kix's group and the retired ones, for callers that read nothing but records: the operator's start, `kix operator` commands, and `refuse_older_operator` under the deploy lock, so an add-on API that is down cannot stop them. Lenient callers decide what they cannot do without a group: `Discovery::require_kinds_of(ids)` refuses when one of `ids` has a kind that discovery lacks in an unavailable group, and `LiveObjects::list`/`of_listing` call it, and so does `inventory::read_candidates` (behind `planner::keep_shared` and `keep_held`), which finds each candidate's API by group and kind; so a plan or deploy stops only for the build's objects, the prune candidates, and the kept objects; `baseline::of_live` and the record conversion (`convert::refuse_partial_listing`) refuse on any unavailable group, because they read every Kix object; `observe` marks the objects of an unavailable group `Presence::Unknown` and `kix status` warns. Strict callers: `gc`, `snapshot`, `diff` and `plan --read-only`, `rollback`, `attest`, the operator commands, and `prune_guard::delete_in_order`. A CRD's kind can be missing from the document for a moment after the CRD is Established; nothing in discovery waits for it, and the CRD's readiness waits under its own deadline. `merge_discovery()` lets the fresh entry win per (group, kind) only when no group version was unavailable; otherwise the cached entry wins and only new keys are added, so an unavailable preferred version does not move a cached kind to an older version's URL. `FakeApi` serves the aggregated document, and the plain documents after `FakeApi::legacy_discovery()` (to test the refusal); it serves `TWO_VERSION_GROUP` at v1 and v1beta1. `FakeApi::fail_next` on a group version path makes it `Stale` (5xx) or leaves it out (404). `merge_discovery()` / `discover_group()` also serve the scheduler (see scheduler.rs notes). A build that moves an object between two groups that Kubernetes serves as one stored kind (`kinds::ALIASED`, today core `Event` and `events.k8s.io` `Event`) is refused by the planner (`PlanError::AliasedMove`, from `PackageDiff::aliased_moves`), because the deploy would write the object through one group and prune it through the other. `find()` is the one lookup of an API, by group and kind: the scheduler's reads and writes (`KubeResources::cached`, `refresh_until_found`), the plan's last-run reads, the dry run's classifier, `apply::namespaceless`, `kix gc`, and the operator's `delete_closure` all go through it. `lookup_kind()` is the one answer to "does the cluster serve this kind" for a delete: it reads the cache, and on a miss discovers the object's group afresh (settled, as `discover_groups` does). It returns `KindLookup::NotServed` only when the cluster lists no such group or every version of the group answered without the kind, and an error when an aggregated API does not answer. `KubeResources::prune` (deploy and rollback) and `prune_guard::delete_in_order` (gc and the operator) report a kind it does not serve as `Pruned::NotServed`, which counts as gone: no object of an unserved kind can exist, so it neither fails the prune nor holds back what it depends on. `api_for()` maps a `ResourceId` to its `Api` (see below)
- `inventory.rs`: `fetch_managed_resources()` / `sweep_managed()` (take a `SweepScope`, see below; parallel LIST with the managed-by label selector, at most `DEFAULT_SWEEP_CONCURRENCY` = 8 in flight on spawned tasks (`KIX_SWEEP_CONCURRENCY`; sixteen drew sixteen 429s from a small cluster, each retried once, each a WARN line; the retry itself now logs at debug and only a request that outlasts its retries warns), then `one_per_object()` keeps each object once by UID, because Kubernetes serves some kinds under two API groups (Event under core and `events.k8s.io`); the copy read through the group of a Kix cluster's `managedFields` entry wins, else the first in discovery order (`fetch_parallel` sorts the LIST results by discovery index first). Then `partition_sweep()`: an object with a `managedFields` entry under a Kix cluster's field manager, its own or the legacy `kix` (`fieldsv1::written_by_kix`, any operation, so Kix's bookkeeping `Update` counts), is managed whatever owns it and whatever annotations it carries; Activation records are managed too, since Kix writes some under other field managers (`kix-cli` for records it hands to the operator, `kix-migrate-domain` for records a domain move copied); any other object is not Kix's: owned ones are controller children and dropped, an `Endpoints` named after a labelled Service is that Service's mirror and dropped, and the rest go to `ManagedSweep::copies` (an operator leaves the data volumes it makes unowned, so deleting its custom resource keeps the data, and copies a custom resource's labels onto the Events it posts), which no `SweepScope` filters and only `gc --full-scan` reads; an object recreated by a restore tool loses Kix's entry, so it counts as a copy until Kix applies it again, even when a revision names it; the LIST returns `managedFields` in full, so the rule needs no extra request; controllers copy labels and annotations onto what they derive, so the label only finds candidates and the field manager is the proof; `sweep_managed()` returns both lists plus `ManagedSweep::forbidden` (resource types that answered 403: a fact about the account, recorded so `diff` and `gc` can print "N not listable with this account" instead of passing off a narrower view as complete), `fetch_managed_resources()` only the managed one. Any other list failure that survives the transport's retries is an **error**, never an empty list: the old warn-and-skip made `kix diff` report every PackageInstance as "will be created" during an apiserver restart (429 "storage is (re)initializing"), and a plan built on a partial sweep is wrong in ways the user cannot see. Same rule in `deploy.rs`: a failed live reconstruction of the previous state is an error, not a first deploy. There is no kind skip list: the old `SKIP_RESOURCES` fed both the sweep and apply-path discovery, which made every listed kind undeployable (helmchartconfigs.helm.cattle.io broke the first rke2 deploy that way; CSIDriver and StorageProfile were on it too).
- `owned_view.rs`: `normalize_for_diff()` strips server metadata **including managedFields**; never call it before drift hashing. `kix_owned_view()` is what `plan --read-only` and `snapshot` compare against a build: the object projected onto Kix's `Apply` fieldset (`fieldsv1::project`) with `apiVersion`/`kind`/name/namespace restored; objects with no Kix `Apply` entry fall back to `normalize_for_diff()`. `hide_unbuilt` replaces each `env`, `command`, `args`, and ConfigMap value that none of the given builds sets at the same place with `LIVE_VALUE_NOT_SHOWN` and returns their paths; the dry-run answers, `not_kept`, `origin::live_drift`, and `Observed::redacted()` call it, and so does `redact` for an object without a Kix `Apply` entry. `redact` also hides live Secret values: a key matching the build reads as the build's value (under `stringData` when the build sets it there), any other as `LIVE_VALUE_NOT_SHOWN`, and a key the build takes from its SOPS file (`kix.run/secret-sources`) is left out, since the build holds no value to compare
- `inventory.rs` sweep scope: the LIST selects by `app.kubernetes.io/managed-by=kix` only, because the compiler stamps no per-cluster label on ordinary objects; `scope_sweep()` then filters client-side. `sweep_managed()` lists the Activation records **after** the objects (`tenancy::read()`, one unfiltered LIST) and returns them as `ManagedSweep::tenancy`, so callers never read a Tenancy of their own: a deploy creates its record before any object names its hash, so every hash on an object listed earlier belongs to a record the later LIST returns. Reading records first would let a Kix cluster whose first deploy lands between the two LISTs look unattributed. `SweepScope::Cluster(name)` keeps what `attribute()` calls `Ours` or `Shared`: an object is attributed by `Tenancy`: for a Kix cluster read from revisions, through the revisions of its needed records that name the object's group, kind, namespace, and name; for one read from records, through the record hashes the object names (`tenancy::named_hashes`: every `kix.run/activations` entry plus its own identity hash, so a record attributes itself); split by the records' `kix.run/cluster` label (`tenancy::Tenancy`; an unlabelled record counts as cluster `?`; an empty name owns no record, which is what the operator passes for a record naming no cluster). `Foreign` objects go to `ManagedSweep::foreign` (`inventory::Foreign`: one object count and the set of clusters they name, so the skip line's count of clusters matches its list); `Unattributed` ones (dead hashes only, no annotation, unstamped, and no `Apply` entry of the named cluster, which makes an object no record names `Ours`) always go to `ManagedSweep::unattributed`: "no other cluster has records now" is no evidence of ownership, because another cluster's records may have been deleted while its objects remain. `ManagedSweep::scope_notes()` renders the skip lines. `SweepScope::Records { cluster, hashes }` keeps objects naming one of the given record hashes whether or not the records still exist (deploy's rebuild-from-live), and counts the cluster's other objects in `ManagedSweep::other_builds` for the "`kix gc --full-scan` finds them" note; `SweepScope::All` is `kix status`'s sweep (`observe::observe`). Shared orphans, in plans: `split_shared_orphans()` (live objects in hand: operator, gc --full-scan) and `split_shared_orphans_live()` (one GET per candidate through `discovery::api_for`, then the records; a non-404 GET failure is an error) move an orphan another Kix cluster still deploys (`Tenancy::still_deployed_by_others`: its `Apply` entry under that cluster's field manager, a revision of one of its needed records, or, for a cluster read from records, a non-Superseded record its `kix.run/activations` names) out of the prune list as a `SharedOrphan`; `never_pruned` kinds stay with the prune list, which already keeps them. `kix::plan::keep_shared` wraps it for deploy, rollback, and soft gc, and `plan::PackageDiff::keep_shared` shows those objects as kept in the package plan. `discovery::api_for()` is the one `rid` → `Api` mapping for GET, DELETE, and apply: a namespaced object whose manifest names no namespace goes to `default`, where CLIs before the refusal below applied it. Readiness polling (`readiness::wait_for_ready`, which takes the `ResourceId`) goes through it too. `apply::apply_resource()` refuses such a manifest (`ApplyError::NoNamespace`, judged by `apply::is_namespaceless()` against discovery) before any request, `kix deploy` checks the whole plan with `apply::namespaceless()` before the engine starts, and `kix plan --read-only` prints the same `NoNamespace` error for each such resource under its plan (exit code 2), so Kix never creates an object whose live id (`default`) differs from its build id (`_cluster`). The compiler refuses the same thing at eval for the kinds whose scope it knows (cross-resource check 18).
- `prune_guard.rs`: `PruneGuard::delete` is the only way a prune deletes: `KubeResources::prune` (deploy, rollback, and the operator's reconcile), and `delete_in_order` for gc's `delete_resources` and the operator finalizer's `delete_closure`. `delete_in_order(client, cluster, DeleteOrder, budget, cancel, report)` owns the loop both share: it discovers, opens the records, and walks the order (`DeleteOrder::walk`, up to 64 deletes at a time) with the propagation `DeleteOrder::propagation` gives each object (as deploy's prune does; `delete_once` turns `Foreground` into `Background` for an object with finalizers, so that Kubernetes deletes nothing the object owns while its controller may still refuse the deletion), waits after each delete through `readiness::wait_gone`, and reports each `Step` (`Waiting(status)` while the object is still there, then `Done(&Removal)`) as it happens and returns one `Removal` per object (`NeverPruned` for a kind `lifecycle::never_pruned` protects, `Pruned(Pruned)` once a deleted object is gone or `Pruned::NotServed` for a kind the cluster does not serve, `Stuck(Stuck)` for one still there after the budget, `HeldBack { by, shared }` for one that an object still on the cluster depends on (`DeleteOrder::hold_back`; `shared` when `by` is kept because another Kix cluster deploys it), `Cycle` for one the walk cannot order, `Cancelled` once the token fires, or `Failed(PruneError)`), sorted back into the order's sequence. When every object is protected it sends no request. The callers only print or log the outcomes, except that the operator's `delete_closure` (budget `READINESS_TIMEOUT`, cancel token `Context::shutdown`) returns `OperatorError::DeletionUnfinished`, naming up to five leftovers, when any removal is `unfinished()` (still live and still this cluster's: not `Kept`, nor held back by a `Kept` object; `still_live()` is what holds back); `handle_delete` then posts a `DeletionUnfinished` Warning Event through the operator's one shared `Recorder` (`Context::events`, so repeats aggregate into one Event's series) on the Activation (unless the operator is stopping), keeps the operator's finalizer, and the controller's error policy tries again after 30 seconds. It GETs the object, reads the heads, records, and revisions once per guard (reread when the object's `kix.run/activations` names a record hash the last read does not settle, or when it carries an `Apply` entry of another Kix cluster whose records in the last read do not name it, `tenancy::settles`), returns `Pruned::Kept` for an object another Kix cluster deploys (`Tenancy::still_deployed_by_others`: an `Apply` entry under that cluster's own field manager together with a kept-orphans revision of that cluster naming the object; a non-`Superseded` record or the record its lock names whose revisions, other than kept orphans, name the object; or, for a cluster read from records, such a record's hash in `kix.run/activations`. An entry of a cluster none of whose records name the object keeps nothing) and `Pruned::AlreadyDeleting { uid }` without a request for one that already has a `deletionTimestamp`, and otherwise deletes with `Preconditions { uid, resourceVersion }` from its read and returns `Pruned::Deleted { uid }`. The preconditions hold the facts the judgment read (the uid, the `managedFields` entries, the record hashes in `kix.run/activations`, and `deletionTimestamp`) until the delete, but Kubernetes refuses on any write, such as a controller's status update. So a 409 makes `delete` read and judge the object again (`delete_once`), up to `DELETE_ATTEMPTS` (5) times: a status write is deleted through, and another cluster's first apply under its own manager (which changes `resourceVersion` even with the same content) or its stamp is found and kept as shared. The module doc of `prune_guard.rs` gives the argument that a delete cannot remove what another Kix cluster is deploying, and the one case it does not cover. Only an object written between every read and delete is `Pruned::Changed`. The scheduler reports `Pruned::Kept` as `DeployEvent::PruneKept` and `Pruned::Changed` as a failed delete node. `DeployResult::pruned` counts only deletes (`already_gone` counts orphans already gone), and `DeployResult::kept` counts this cluster's orphans held back by a non-shared object or a cycle; `RunEnd::of` fails a run with `kept > 0`, and the JSON `summary` carries `kept`. gc counts a changed object as failed and its non-shared held-back objects as left (`Deletions::left`), and fails on either. A changed object sets `orphans_left` so the record keeps naming its build, and gc does not clear `orphansKeptFrom` after one. `fake_api.rs` (feature `test-util`) is the in-memory apiserver its tests, gc's, deploy's rebuild-from-live, and the operator finalizer's use; it honours `metadata.finalizers` (a DELETE of an object with finalizers sets `deletionTimestamp`, and removing the last finalizer deletes it) and `ownerReferences` (a DELETE deletes the dependents once the owner is gone, and under `Foreground` it deletes them at once and the owner keeps `foregroundDeletion` until its `blockOwnerDeletion` dependents are gone), and `remove_finalizers`/`patch_object` play the controller.
- `kept.rs`: `not_kept(sent, stored)`, the fields of an applied manifest the server did not store as sent (`NotKeptField { path, change: Dropped|Changed, sent, stored }`), and `describe` for the one-line warning. Called by `apply::apply_resource` on every apply; see "Fields Kubernetes would not keep" under `kix plan` for what counts as kept. `fake_api` serves server-side apply (stored as sent, `dryRun=All` not stored, `FakeApi::on_apply` to model a pruning CRD or a webhook) for its test
- `field_manager.rs`: the field manager name each Kix cluster applies under, `kix/<cluster>` (`FieldManager::of`). A cluster name holds no `/`, so it never equals `kix` or `kix-migrate-domain`, and the label value limit (63) on each record keeps it under Kubernetes' 128. `Manager::parse` reads any name (a cluster's, `Legacy` for `kix`, or `Other`); `FieldManager::whose` relates a name to one cluster; `counts_as_own` (its own name, and the legacy `kix` until the migration moves those entries) is the one predicate every reader of "the fields Kix owns" uses, and `apply_entry` picks the cluster's own `Apply` entry, else the legacy one. `other_clusters_applying` lists other Kix clusters with an `Apply` entry, which the prune guard keeps for.
- `migration_write.rs`: the one JSON patch that moves an object an older Kix applied onto this Kix's bookkeeping (`needed`, `write`, `Rule`); see "Migration to revisions".
- `revision/` (`mod.rs`, `spec.rs`, `map.rs`, `store.rs`, `applied.rs`, `keep.rs`, `crd.rs`): `PackageInstanceRevision`. `spec.rs`: `RevisionSpec` (`format`, cluster, `Slot` of `Instance` with the package's optional `lifecycle`, `ClusterLevel`, or `KeptOrphans`, sorted `RevisionObject`s, one per object and build hash, each with the objects it depends on by name in `needs`: `Need` with group, kind, namespace, name, and the `kix.run/depends-on` relation as `as`; and sorted `imports`, one `RevisionImport` per import marker with its namespace, name, object hash, `target` (`ImportedObject`: `apiVersion`, kind, namespace, name), `needs`, and `manifest`, the marker's `MarkerManifest`). A kept-orphans entry also holds `instance` (`InstanceName`), the package instance whose revision named it. An entry whose package set `whenRemoved = "keep"` holds `whenRemoved: keep` (`WhenRemoved`), which `kept_when_removed` reads. Kix writes format 3 (`FORMAT`), the first with `imports[].manifest`, `objects[].instance`, and `objects[].whenRemoved`: a reader that dropped a field it does not know would compute another name, so an older Kix refuses format 3 as `ReadError::Newer`. A format 2 spec reads as written; a format 1 spec, which an earlier build of Kix wrote, has no `format` field, no `needs`, no `imports` (its markers are among its objects), and no lifecycle, still reads, and serializes as it was stored so its name still matches (`RevisionSpec::records_edges` tells them apart), `name_of` (cluster name and 32 hex digits of the spec's SHA-256), `Revision::from_object` (refuses a `spec.format` above 3 with `ReadError::Newer` before it checks the name, then checks the name against the spec), `RevisionObject::of_manifest` (an entry with the object hash of a build manifest), `RevisionSet::of(cluster, graph)` (one revision per instance and the cluster level; the build's Activation record is left out; markers go to `imports`, so an import instance's revision has no objects), and `check_size` (`TooLarge` past `MAX_BYTES`). `map.rs`: `RevisionMap`, the record's `status.revisions` (`format`, `instances`, `clusterLevel`, `keptOrphans`). Kix writes map format 2 (`MAP_FORMAT`) and reads 1 and 2 (`READS`); `UnreadableMap` for another format. An older Kix that reads only format 1 refuses a format 2 map as written by a newer Kix. `activation::name_kept_orphans`, which `kix gc` uses on a record a deploy has not converted, also sets format 2. `RevisionMap::package_index` lists each instance's objects and markers, the marker's hash in `RecordPackageIndex::imports`, so placement reads the build as it was and `kix status` reads a marker without looking for it. `store.rs`: `Revisions` (`create`, which accepts an existing readable revision of the same name, replaces one that is `NameMismatch` or `Malformed` (deleted with a `uid` precondition, created again without applied hashes), clears the applied hashes of one that is `UnreadableApplied`, refuses one that is `Newer` (decided from the raw `spec.format` before the typed parse) or still unreadable after the repair, and on `StoredDifferently` deletes the object it just created (with a `uid` precondition) and returns the error; `get`, `list` by the `kix.run/cluster` label, `list_all`, `write_applied`, `clear_applied`, and `write_fixed` on status, `delete`). `applied.rs`: `AppliedHashes`, an object's applied hash from the revisions that name it (see "The one planner"). `keep.rs`: `needed` (the revisions the records Kix needs name), `unneeded` and `clean` (delete the rest under the lock; `CleanError` when the record list lacks the current or the lock's record, or a map is unreadable), and `rebuild_kept` (names a rebuilt kept-orphans revision on the current record, for `kix gc --full-scan`). `crd.rs`: the definition, with a status subresource and a `self == oldSelf` rule on `spec` (number 3 in `own_crds::all`, which added `imports[].manifest`, `objects[].instance`, and `objects[].whenRemoved` to number 2's `format`, `needs`, `imports`, and `slot.lifecycle`; `ensure_all` replaces a lower number when a run takes the deploy lock, before it writes a revision).
- `own_crds/` (`mod.rs`, `definitions.rs`, `ensure.rs`): Kix's four own CRDs, installed and updated by the program; see "Deploy lock".

- `fieldsv1.rs`: pure fieldsV1 interpreter (no cluster access): `kix_fieldset(obj, manager)` extracts the SSA managedFields entry that holds the fields the Kix cluster applied (`FieldManager::apply_entry`) from TYPED metadata; `project()` implements fieldsV1 semantics (`f:` members with empty-subtree-as-atomic-leaf, `k:{...}` associative-list key matching, `v:` set values, `i:` positions, and `.` node-itself; live array order preserved; entries missing from live are skipped = deletion detection); `applied_content_hash()` is the ONE shared stamp/check recipe: merge typed metadata → project onto Kix's fieldset → strip the retired notes (`sent::strip_retired_notes`) → Blake3 over canonical JSON. Revisions store it in `status.applied`; an older Kix stored it in `keys::APPLIED_HASH`, which Kix still reads for records without a map. Fixture-tested against real recorded apiserver objects in `tests/fixtures/`
- `drift.rs`: `owned_ceded_fields_match(manifest, obj, manager)`, the third clause of the planner's rule: it projects the live object and the apply body (`apply::forced_manifest`) onto `kix/<cluster>`'s own fieldset and compares the parts each ceded path covers (`apply::covered_part`); a ceded field another manager took is not compared. Runtime drift check of one live object: `check_object(obj, applied)` takes a raw object (never through `normalize_for_diff`, which deletes managedFields) and compares its current applied-content hash against `applied`, the applied hash its caller read through `revision::AppliedHashes` (`revision/applied.rs`): from `status.applied` of the revision that names the object (by build hash and identity) when a record that is not `Superseded` and has a readable `status.revisions` names that revision, and from the `kix.run/applied-hash` annotation otherwise. A revision with no entry for the object gives `None`; the annotation does not stand in for it. `AppliedHashes::load` lists the Kix cluster's revisions only when one of the records has a readable map. Verdicts: `InSync`, `Drifted { foreign, unrecorded_scale }`, `Unstamped` (applied hash not known, NOT drift), and `NoFieldset` (managedFields stripped). `observe.rs` runs it on every object `kix status` checks, and `kix diff` on the objects it compares. Attribution: `foreign_owners` flattens every other manager's fieldsV1 into field paths with manager/operation/subresource/timestamp, excluding ONLY `subresource == "status"`, and lists as `unshared_paths` the ones Kix's `Apply` entry does not also own. A `/scale` write appears there (subresource `scale`, `spec.replicas`, no timestamp) only when it sets a non-zero value and some manager owned `spec.replicas` before it. Any other `/scale` write (to 0, or after a scale to 0, as `kubectl scale --replicas=0` and back does) takes `spec.replicas` from Kix's `Apply` entry and records no owner (apiserver ScaleHandler plus skip-tracking for objects without managedFields). For Deployment, ReplicaSet, StatefulSet, and ReplicationController whose live `spec.replicas` no entry owns, `unrecorded_scale` hashes Kix's projection with `spec.replicas` set to each value 0..=1024; a match against the applied hash yields `UnrecordedScale { deployed, live }` and proves replicas is the only Kix-owned field that changed. Not attributed: a custom resource's `/scale` (its replicas path lives in the CRD), an unrecorded replicas change combined with any other change to Kix's fields, and other changes that no entry records. PI `spec.driftIgnore` evaluation is a marked TODO hook
- `observe.rs`: the core of `kix status`. `observe(client, discovery, records, ObserveScope)` reads every current record with its `Failed` and `Partial` records and the newest `Failed` record that failed after it (`Records::all_current_deploys`, one list, before the sweep, so every object a record lists is on the cluster unless it is gone) and sweeps once (`SweepScope::All`; copies never match). For each Kix cluster in scope it returns a `ClusterView`: the record and one `ObjectView` per object the deploy should have, with `presence` (`Present`, `External` for an import marker an older Kix applied, when its live object is a marker; an import marker the record's package index lists in `imports` is not an object the deploy made, so the view leaves it out, `Missing`, or `Unknown` when the kind answered 403 in the sweep), `content` (`drift::check_object`), `readiness` (`readiness::check_readiness`, with `readiness::not_ready_reason` as the text; an object `readiness::is_immediate` accepts, such as a ConfigMap or a ClusterIP Service, is `NotApplicable`). A Deployment, StatefulSet, or DaemonSet that is not ready is then described from its pods by `readiness::live_not_ready_reason` (`describe_from_pods`), the same text a deploy's wait prints, at one or two list requests per such workload, `deleting` (`Deleting { since, finalizers }` when the live object has a `deletionTimestamp`), and the expected objects it depends on: from the `needs` of the record's revisions (`edges::Edges::of_revisions`), or from the live object's `kix.run/depends-on` note when the record has no readable map or the object is in a format 1 revision (`noted_depends_on`). `ClusterView::leaving` lists the swept objects that the sweep's tenancy attributes to the cluster (`Tenancy::owners_of`), that join no expected object by identity hash or name, and that are being deleted: the objects that left the build and are still finalizing. Each one's package comes from the instance revisions of that Kix cluster (`migrate::Instances`), or from its live `kix.run/package` note when an older Kix wrote it. The expected set is the record's `packageIndex` (`ExpectedFrom::Index`); a record without one follows `kix.run/depends-on` from the record's own live object (`ExpectedFrom::DependsOn`), skipping a dependency that is the object's `kix.run/sops-source` or a file the local store holds; with neither, `ExpectedFrom::Nothing`. An expected object joins a live one by identity hash, then by name, so an older version a failed deploy left is present. Names come from the index's `names` (an index without `groups`, written before indexes stored groups, does not say an object's API group: the live object found by identity hash says it, else the one served group with that kind, and when several groups serve it the object is `Presence::Ambiguous`), then the live object, then `store_graph::lookup_hashes` (one call, only for the hashes still unnamed), else `Unknown/(hash: ...)`. `ClusterView::failed` (`FailedDeploy { record, objects }`) holds that failed record and the objects of its build whose kind, namespace, and name the current view does not have (`failed_only`), built and checked by the same `view`; `kix status` reports it as a problem (`failed_deploy` in the document, `summary.failed_deploys`, exit 2). `ClusterView::stopped` (`StoppedDeploy { record, written }`) holds every `Failed` and `Partial` record with the number of live objects whose applied hash that record's revisions hold and the current record's do not (`AppliedHashes::written_by`, which picks the oldest record by `Record::stopped_order`; the plan's `Ledger::applied_by` uses the same rule to label its `AppliedByRecord` writes). The count is `None` when the record's revisions cannot say: no readable map, a named revision not read, or a revision with objects and no applied hashes. The `AppliedHashes` the view judges content by consults all of them, so such an object reads as in sync under the current deploy and is counted under the stopped deploy instead; `kix status` exits 2 while a `Failed` record's count is above zero (`summary.stopped_deploys`). A `Partial` record only warns. `at_risk()` and `ClusterView::needed_by()` are pure functions over the view. Tests on `FakeApi` in `observe_tests.rs` Each `ObjectView` also carries the live `uid` and `resource_version`, `needs` (the revisions' `Need`s, or the live `depends-on` hashes mapped to named objects with no role), `applied_hash` (`AppliedHashes::for_live`, or `entry` for a missing object), `records` (`Tenancy::records_holding` plus the view's record) and `lifecycle` (the instance revision's `Slot::Instance` lifecycle, else the live `kix.run/lifecycle`), both set by `held_by`, and `unread`, why a `Unknown` or `Ambiguous` object was not checked (`Apis::unread`: 403, an unavailable group, or a kind a `partial` discovery lacks). `ClusterView::kept` lists the kept-orphans revision's objects joined with live ones (`kept`), and `Observation::copies` the sweep's copies. An instance revision without its PackageInstance indexes an empty instance hash, which `view` skips.
- `manifest/keys.rs`: the one place the Kix domain is spelled in Rust, and the annotations, labels, CRD names, API groups, and tool URIs built from it that the CLI and operator use. Keys only the Nix library writes live in `kix/lib/core/annotations.nix` alone. Reads of a Kix key go through `keys::get` / `get_meta` / `contains_meta`, never a direct map lookup: those are the one place a retired domain is tried as a fallback. A test fails if any other file in `kix/` or `cli/` spells a Kix domain in a string literal. The Nix half is `kix/lib/core/annotations.nix`.
- `legacy_domain/`: everything that exists only because clusters were deployed under a retired domain: the read fallback, the load-time manifest upgrade (keys, labels, and a record's own `apiVersion`), the bookkeeping null-outs, the gate that refuses an unmigrated cluster (`check_discovery`, run by `Records::open` and by `kix diff` and `kix plan`, which read objects but no records), and the migration itself. Four one-line hooks reach it. `DOMAINS` empty makes all of it inert.

## Key patterns

**Identity-hash** is the core primitive: the first 32 characters of a Nix store path. An identical hash means identical content and dependencies, so change detection is a hash-set comparison rather than a deep diff.

**StoreGraph** is the in-memory DAG built from `kix-packages.json` and Nix store references. Change detection, plan display, stamping, and GC all operate on `StoreGraph` pairs (old and new).

**Keyed-list diff.** The diff engine matches K8s arrays by natural keys (containers by `name`, ports by `name`, env by `name`, and volumeMounts by `mountPath`; other lists of objects by `metadata.name` or `name`), not by position. Without this, reordering items produces false diffs.

**Waves** are computed with Kahn's algorithm on the `kix.run/depends-on` DAG, with the RBAC edges `graph::dependency_pairs` adds. Resources within a wave are independent and sorted lexicographically for determinism.

**Annotations** are stamped on the build: the library writes `kix.run/depends-on`, and `stamp.rs` adds `kix.run/identity-hash`, `kix.run/package`, `kix.run/package-namespace`, and `kix.run/lifecycle` when a build is loaded. The scheduler, the graph commands, bundles, and stored builds read them from the build rather than from raw store paths. Kix never sends them (`sent::of`), so no live object carries them: what a Kix cluster knows about its graph lives in its revisions.

**Builder abstraction.** The `Builder` trait (`eval/evaluator.rs`) is what a project's builder does: evaluate a cluster, list clusters, list packages, list a cluster's packages, and list a cluster's image options. `PackageInfo` and `InstanceInfo` carry `package`, the id of one of Kix's own packages (`harbor`, `experimental/coredns`, the id change records use) or `None` for a project's own package, an inline package, or an import. `kix list packages -o json` prints it on every row, as `null` when there is none. `InstanceInfo::active` (the library's `isActive`, `true` when an older development library leaves it out) is false for an optional instance that nothing activated, which `kix list packages <cluster>` shows as `inactive (optional)`. `kix list packages <cluster>` hides an `available` row when an instance runs its package: by package id for one of Kix's own packages, and by name for a project's own package, which has no id because Nix cannot compare two package functions. Its contract does not assume the work happens locally: a result names store paths the builder has made available in the local store. It has two implementations: `LocalBuilder` (production, which shells out to the `nix` CLI) and `MockBuilder` (tests, which runs without Nix).

**Operator mode** (`--operator` flag on `deploy`, `rollback`, and `gc`). Instead of calling the reconcile engine directly, the CLI creates or patches Activation CRs and watches their status while the operator applies the resources. Building and plan display still happen locally because they require Nix. It supports three flows:
- `deploy --operator`: build locally → show plan → apply Activation CR with source path → watch status.waves
- `rollback --operator`: find superseded activation → submit a request on the target record (`spec.source` and a new `spec.request`) → the operator queues it again and deploys it as a new record → watch progress until `status.finishedRequest` is the request
- `gc --operator`: delete the Superseded Activation records the retention policy retires → the operator removes its finalizer and deletes no resources (it tears resources down only for an Active, Deploying, or Degraded record, and keeps Namespaces and CRDs even then, plus any object another Kix cluster's current build contains, through `PruneGuard`)

**Operator K8s Events**. The operator composes two `DeployObserver`s over the same `DeployEvent` stream: `OperatorObserver` emits structured tracing logs, and `K8sEventObserver` publishes K8s Events on the Activation CR via `kube::runtime::events::Recorder` so `kubectl describe activation` and downstream log aggregators surface the deploy timeline. Events are fire-and-forget (`tokio::spawn` per publish, failures logged at `debug` and dropped): they are telemetry, never part of deploy correctness. It suppresses Pending and most Running verdicts to stay under the cluster Event rate budget, and emits Normal/Warning Events for plan, other terminal verdicts, prune, drift, replace (reason and action `Replaced`, naming the changed fields), hydration, and finalization. A node that is ready with `NodeDetail::PendingRestart` gets a Warning `RestartPending` Event in place of `ResourceReady`, so an operator deploy tells someone a workload waits for a restart. Both observers call `observer::is_unchanged_and_ready` (`Ready` with `Applied(Unchanged)` or `Applied(Skipped)`) for an object the run did not change: it gets no Event, and its log line is at debug level, because a drift repair visits every object. An unchanged object that fails, times out, or is cancelled is reported like any other. The log lines `Live change detection complete` before a run and `Reconciliation complete` or `Repair finished` after it carry the `unchanged` count. No Event carries it: the recorder counts a repeated Event on the first one and keeps the first one's note, so the number would be out of date. See `cli/kix-operator/src/k8s_events.rs`.

**Operator reconcile loop prevention.** The operator uses a stream-level generation filter to drop status-only updates. All status writes go through the status subresource (`patch_status`), which doesn't bump `metadata.generation`. The controller dispatches by phase: Queued CRs trigger a deploy, Active CRs trigger drift detection, and Superseded CRs are no-ops.

**Unified reconcile.** The operator drives only records that name a build in `spec.source`. In every phase it leaves a record without one, such as a record a direct `kix deploy` wrote, with no finalizer, no repair, and no error. Both new deployments and drift correction use the same path: load desired manifests, fetch the live Kix-managed resources of the record's Kix cluster (its `kix.run/cluster` label, else `spec.cluster`, else no cluster: an empty name that owns no record; `SweepScope::Cluster`), compare identity hashes and drop orphans another Kix cluster's current build still contains (`LivePlan::sweep` via `live_changes` in `plan/live.rs`), build the plan, and apply with `PrunePolicy::Delete`. **Requests.** Before writing one, `kix deploy --operator` and `kix rollback --operator` call `operator::require_requests`, which reads `activation::features::read` (the `kix.run/operator-features` annotation the operator writes on the Activation CRD at startup with `features::publish`) and refuses an operator that does not list `requests`, so a new CLI never waits on an old operator. They write a random token to `spec.request` through `Records::submit` (`activation::new_request`) and wait in `watch_activation_progress` until `status.startedRequest` and then `status.finishedRequest` equal it, so a record that was already Active is not taken for the answer. A direct deploy never writes the field, and `Record::pending_request` reads a record without it, or whose request equals `status.startedRequest`, as having none. The controller acts on a pending request by phase: a `Superseded` or `Failed` record is queued again (`Records::requeue`, which also starts the request) and deployed in the same reconcile through `start_queued`, the Queued path; a Queued record starts the request before its checks, so a refusal answers it; the current record (`Active` or `Degraded`) starts it and runs `Reconcile::Redeploy` without the Queued checks, staying current throughout. A Start, Redeploy, or Resume that returns `Ok` writes `status.finishedRequest` (`Records::finish_request`; a Resume finishes the record's `status.startedRequest`). A Redeploy that returns an error writes `status.failedRequest` (`Records::fail_request`: the request, `redeploy_failed_reason`, and the time) instead, because the record stays current and no later reconcile runs that request again; `watch_activation_progress` returns that reason as the error once `failedRequest.request` equals its request. An older CLI never reads the field and keeps waiting, since `finishedRequest` does not change. `controller::Reconcile` names the four kinds: `Start` (a Queued record; writes the lifecycle and reads the last runs of its Jobs, so a failed rerun Job runs again once per request), `Redeploy` (a request on the current record; the same, and the record stays current), `Resume` (a Deploying record; writes the lifecycle, reads no last runs), and `Repair` (an Active or Degraded record; leaves the lifecycle alone, reads no last runs). Only a repair runs with `OnErrorPolicy::Continue` (`Reconcile::on_error`): the operator never forces, so an object another field manager changed, such as by `kubectl scale`, fails its apply with a conflict on every repair, and the repair goes on with every other object, skipping only the failed object's dependents. The failure is an Event and a log line like any failed node, and `after_run` turns a repair that ends with a failed object into an error, so `error_policy` requeues the next repair after `ERROR_REQUEUE_INTERVAL` (30 seconds) instead of the 300-second success interval. The live cluster is the old state, scoped to one Kix cluster. **Retries.** `LivePlan::run` never marks a record Failed (`mark_failed_on_abort: false`); `controller::after_run` decides. A Start or Resume attempt that fails is a failed attempt (`Reconcile::counts_failed_runs`), whatever stopped it: reading the build's index (`start_queued`, where the record is still Queued), loading the build or sweeping the live objects (`controller::sweep`), or the run itself unless the operator's shutdown cancelled it (`Context::shutdown`, in `after_run`). `after_failed_attempt` reads the record's `status.failedAttempts` (`Record::failed_attempts`, 0 when absent), adds one, and writes it with the cause (for a run, the first failed object's message) as `status.failure.reason` (`Records::fail_attempt`), posts a `DeployRetrying` Event, and returns the error so `error_policy` retries after 30 seconds while the record stays Deploying. Once the count exceeds `Context::deploy_retries` (`KIX_DEPLOY_RETRIES`, default `DEFAULT_DEPLOY_RETRIES` = 10, read at startup by `controller::deploy_retries`; `0` fails at the first stop as the CLI does), `fail_attempt` with `give_up` marks the record Failed when it is Queued or `phase_on_abort` permits, with a reason naming the attempts and the last failure (`gave_up_reason`), posts `DeployFailed`, and returns `Action::await_change()`, so the caller finishes the request and `kix deploy --operator` reports `Failed`. `Records::start_request` and `Records::requeue` clear the count, so each new request counts from zero. A Redeploy is not counted: its record stays current and the next reconcile repairs it. Each run gets a child of the shutdown token (`CancelToken::child`), so a stall abort cancels only that run and counts as a failed attempt. **Current record.** `start_queued` supersedes only older Queued records. The current (Active or Degraded) record stays current until the new deploy finalizes, and `Records::finalize_deploy`, which `kix deploy` uses too, supersedes it then and writes `status.previousActivation` and `kix.run/previous`. While `newer_deploy` finds another Queued record, or an operator-driven Deploying record, of the same Kix cluster, the current record's reconcile requeues after 5 seconds instead of repairing or redeploying. A Deploying record without `spec.source` does not hold it, because nothing resumes one whose `kix deploy` process died. Once the new record is Failed, the repair resumes and returns the cluster to the current build. `gave_up_reason` names the record that stays current. `kix deploy --operator`'s `watch_activation_progress` prints `Attempt <n> failed. The Kix operator tries again in 30 seconds.` and the first line of `status.failure.reason` each time `status.failedAttempts` grows on a Deploying or Queued record.

**Error boundary.** Libraries use `thiserror`, and binaries use `miette`.
