---
name: release
description: Cut a Kix release. Picks the next version from the change records in changes/, bumps it, writes the CHANGELOG.md section, opens and merges the release pull request, and confirms CI published the binaries. Use when asked to release Kix, cut a release, or publish a new version.
---

# Releasing Kix

Merging a change to the workspace version in `cli/Cargo.toml` releases Kix.
After the merge, CI builds the release archives and publishes release
`v<version>` in `kix-run/kix`, with that version's `CHANGELOG.md` section as
the release notes and its change records attached as
`kix-<version>-changes.json`. Publishing the release tags the commit
`v<version>`. Until 2027-06-06, CI also publishes a copy in
`kix-run/kix-releases`. `cli/README.md` § Releases
explains how the job decides.

You may merge the release pull request yourself once its checks pass.

Nightly builds are made by a workflow, not by this skill. See § Nightly builds.

## Before you start

- Work in a new worktree from `origin/main`, outside this checkout
  (`CLAUDE.md` § Build caches and disk).
- Check that main is green:
  `gh run list --workflow cli-tests.yml --branch main --limit 1`. If the
  last run failed, tell the person and stop.
- Check that no release pull request is open:
  `gh pr list --search 'Release in:title'`.
- Run `scripts/change-records.py check`, then
  `scripts/change-records.py bump`. If `bump` prints `none`, there are no
  unreleased change records and nothing to release. Tell the person and
  stop.
- If signing, the install script, or the release index changed since the
  last release, rehearse first:
  `gh workflow run cli-tests.yml --ref main -f rehearse=0.0.1`, and check
  that the `rehearse-release` job passes. It signs with the real key and
  installs from a local copy of the release site, publishing nothing.

## 1. Pick the version

Each unreleased change is one file directly under `changes/`
(`changes/README.md` has the format). Read every one, and check that its
`kind` is right. `CLAUDE.md` § Versioning and breaking changes says what
counts as breaking. The kind picks the `CHANGELOG.md` heading:

1. `error`, `### Breaking (shows an error)`: Kix stops with an error that
   says what to change, such as a build that fails until a package sets a
   new value.
2. `silent`, `### Breaking (no error)`: nothing fails, but the result is
   different, such as a package that now looks for its files in another
   folder.
3. `note`, `### Upgrade notes`: nothing to change, but worth knowing, such
   as a first deploy that restarts some pods once.
4. `security`, `### Security`: a vulnerability fix. Its `workaround`, when
   there is one, says how to get the fix without upgrading.
5. `added`, `changed`, and `fixed`: `### Added`, `### Changed`, and
   `### Fixed`.

A record with `older-cannot-read = true` goes first under
`### Before you upgrade` regardless of its `kind`, because after a deploy with
this release, older Kix versions cannot read the cluster at all. Under that
heading, `error` and `silent` bullets start with `Breaking:`.

Fix a record whose kind is wrong. Adding a field, event type, annotation,
option, or command is not breaking. Removing or renaming one is. Each
breaking record says what users change when they upgrade. If a `silent`
record could have shown an error with little work, tell the person. Run
`scripts/change-records.py check` again after any edit.

Then read `version` under `[workspace.package]` in `cli/Cargo.toml`, and run
`scripts/change-records.py bump`. Kix is below 1.0, so:

- If the version is a prerelease, `X.Y.Z-rc.N`, the release is `X.Y.Z`
  (§ Prereleases), whatever `bump` prints.
- If `bump` prints `minor`, raise the minor version and set the patch to 0:
  `0.3.2` becomes `0.4.0`.
- If it prints `patch`, raise the patch version: `0.3.2` becomes `0.3.3`.

Make no other choice: no skipped numbers. If the person names a version, use
it only if it is higher than the current one.

Then run `scripts/change-records.py due <version>`. It lists every record with
`remove-in` at or before `<version>`'s minor version and without
`removed = true`, meaning an error check or compatibility code is due for
removal in this release. For each listed record, do one of the following:

- Remove that code and set `removed = true` on the record in a separate pull
  request, merged before the release.
- Move `remove-in` to a later minor version and explain why in the release pull
  request.

`due` also lists each released `error` record from an earlier minor release
that sets neither `permanent` nor `remove-in`, with the note "set
`permanent = true` or `remove-in`". Inspect the check that emits its ID in
`kix/` or `cli/`: set `permanent = true` when the check stays permanently
(such as a Kubernetes version range or validation check), or set `remove-in`
when it rejects a removed or renamed form (and add `removed = true` if that
check has already been deleted).

Ask the person which option to take unless the reason is clear.
`scripts/change-records.py release <version>` fails while any record is still
due. Because a prerelease skips `release <version>`, also run
`scripts/change-records.py check --release <version>` for a prerelease to
verify that nothing remains due.

### Prereleases

When the person asks for a prerelease (a release candidate, beta, or "rc"):

- If the current version is a release, pick the next version as above and
  add `-rc.1`: `0.7.1` with breaking entries becomes `0.8.0-rc.1`.
- If the current version is already a prerelease, `X.Y.Z-rc.N`, the next
  prerelease is `X.Y.Z-rc.<N+1>` and the release is `X.Y.Z`. Do not apply
  the rules above again. The unreleased records still include the ones that
  made `X.Y.Z` a minor or patch release, and raising again would skip it.

A prerelease is published like a release, with these differences, all
automatic:

- Its notes are written from the unreleased change records
  (`scripts/change-records.py changelog`), so in step 2 skip step 4: the
  records stay where they are, and `CHANGELOG.md` is left alone. The
  Changelog check fails a pull request that changes `cli/` and adds no
  record, so label the release pull request `no-changelog`.
- kix.run lists it as a prerelease and never as the latest release, and the
  docs site keeps serving the last release's docs.
- Kix installs it only when it is named in full:
  `kix self install 0.8.0-rc.1`, `KIX_VERSION=0.8.0-rc.1` for the install
  script, `kix upgrade --to 0.8.0-rc.1`, or a project whose `flake.lock`
  pins the tag `v0.8.0-rc.1`. `kix self install 0.8` never picks it.

The release that follows the prereleases (`0.8.0`) is cut as usual, from the
same unreleased records, with the version taken from the prerelease.

## 2. Edit the files

1. `cli/Cargo.toml`: set `version` under `[workspace.package]`.
2. The lockfiles: run `cargo update --workspace` in `cli/` and
   `cargo update -p kix-lib -p kix-bundle -p kix-container` in `cli/fuzz/`.
   Check that the diff changes only the `version` lines of Kix's own crates.
3. `docs/src/command-output/`: after steps 1 and 2, regenerate the captured
   command output with `nix run ./docs#regen-captures-offline -- --apply`.
   Package version bumps leave these files alone until a release. Revert any
   file where only a timestamp changed. Check the remaining diff: every
   change should come from the new Kix version (such as `kix --version`), a
   package bump, or a change record in this release. Pull requests that
   change Kix, the Kix library, or a package leave untouched captures for the
   release. On the release pull request, the Documentation captures check
   runs on every capture and fails without this step.
4. The change records. First read the section they make:
   `scripts/change-records.py changelog`. If a bullet reads wrongly, fix
   the wording in its record. Then run
   `scripts/change-records.py release <version>`. It moves the unreleased
   records into `changes/<version>/` and adds the section
   `## <version> - <YYYY-MM-DD>`, with today's date, to the top of
   `CHANGELOG.md`. Check that the new section is the one you read. For a
   prerelease, skip this step.
5. The cluster state fixtures. Skip this step unless a record in this release
   has `state = true`. Create `cli/kix/tests/fixtures/cluster-state/<version>/`
   with `written.toml` (setting `version` and `date`) and JSON files captured
   from a live `kind` cluster. Do not construct synthetic JSON objects. Deploy
   a small Kix cluster to a `kind` cluster twice with Kix `<version>`, changing
   one value between deploys so the cluster has both an `Active` and a
   `Superseded` Activation record. Then export the live objects with
   `kubectl get -o json --show-managed-fields`: the Activation records, the
   ActivationHead, every PackageInstanceRevision named in the `Active` record's
   `status.revisions`, and one or two managed objects with their
   `managedFields` (such as a Deployment and its PackageInstance).

   Leave out Secret objects, and replace local project paths and hostnames
   (such as `status.receipt.source.flakeRef`). To keep the folder small, you
   may remove extra instances from `spec.instances` and
   `status.revisions.instances` on the Activation records, along with their
   PackageInstanceRevision objects. Never edit a revision's `spec`, because its
   name includes a hash of `spec`. Delete `expected.json` if present, run
   `cargo test -p kix-lib cluster_state` to generate it, and check every value
   in `expected.json` against the captured objects.
6. Required stops. When a record in the new section has
   `required-stop = true`, add the version to `REQUIRED_STOPS` in
   `cli/kix/src/cluster/stops.rs`. `kix deploy`, `kix rollback`, and the
   operator then refuse a cluster last deployed by an older Kix when the Kix
   deploying it is newer than that release's minor. Skip this for a prerelease.
   The test `required_stops_match_the_change_records` fails unless
   `REQUIRED_STOPS` matches the released change records.
   Records with `older-cannot-read = true` are not added to `REQUIRED_STOPS`.
   Make sure any record that introduces a new revision `spec.format` sets
   `older-cannot-read = true`. Once step 4 moves the unreleased records,
   `a_new_revision_format_has_a_record_that_older_kix_cannot_read` fails until
   step 5 adds a cluster-state fixture folder written in the new format.

## 3. Open and merge the pull request

Commit with the subject `Release <version>`. Open the pull request with the
same title, and the new changelog section as its body.

When every check passes, merge it with a merge commit:
`gh pr merge <number> --merge`.

## 4. Confirm the release

The merge starts the CLI tests workflow on main, and its `runtime`, `build`,
`release`, `without-nix`, and `publish` jobs build, verify, and publish the release.
Follow the run with `gh run watch`. Then check:

- `gh release view v<version> --repo kix-run/kix` lists the three
  platform release archives (`x86_64-linux`, `aarch64-linux`, `aarch64-darwin`),
  `kix-<version>-third-party-sources.tar.zst`,
  `kix-<version>-changes.json`, `SHA256SUMS`, and
  `SHA256SUMS.sig`, and shows the changelog section as the notes.
  Until 2027-06-06, `gh release view v<version> --repo kix-run/kix-releases`
  shows the same files and notes.
- `git ls-remote --tags origin v<version>` shows the tag.
- The site rebuild that `publish` starts writes `kix.run/releases/index.json`.
  Once the "Deploy site to Cloudflare Pages" run finishes,
  `curl -s https://kix.run/releases/index.json | grep <version>` shows the
  release, and the install script installs it:
  `curl -fsSL https://kix.run/install | HOME=$(mktemp -d) XDG_DATA_HOME= KIX_INSTALL_DIR= KIX_VERSION=<version> sh`.
  The temporary `HOME` keeps the check from changing the person's own Kix and
  its `~/.local/share/kix/receipt.json`. For a prerelease, the index entry has `"prerelease": true` and
  `latest` still names the last release.

If `publish` stops at "Sign checksums", the secret `KIX_RELEASE_SIGNING_KEY`
is missing or its public key is not committed in `cli/kix/release-keys/`. Ask the
person to fix it (`cli/kix/release-keys/README.md`), then run the job again.

While `cli/kix/release-keys/` holds no `*.pub` key, "Sign checksums" passes with a
warning and the release goes out without `SHA256SUMS.sig`. kix.run does not
list an unsigned release, so the index and install-script checks above do not
find it, and Kix cannot install it automatically. Tell the person the release
is unsigned and point them at `cli/kix/release-keys/README.md` to add a key.

If "Sign the release index" fails during the site rebuild, either the
`KIX_INDEX_SIGNING_KEY` secret is missing or its public key is not committed in
`cli/kix/index-keys/`. Ask the person to fix it (see `cli/kix/index-keys/README.md`).
While this step is failing, kix.run keeps serving the last signed index, which
expires seven days after it was built. Once it expires, Kix and the install
script refuse to pick releases until a new index is signed.

Give the person the release URL.

If the job failed, read its log, fix the cause, and run the job again. A
second run is safe: it skips any release that already exists, deletes any
draft release left by a failed upload, and creates the tag last. A later push to main can
replace the run for the merge commit while that run waits to start. The
later run then publishes the release, from the later commit.

## Nightly builds

`.github/workflows/nightly.yml` publishes a nightly build of main every day,
with no pull request and no person (`cli/README.md` § Nightly builds). This
skill does not cut them. A nightly moves no change records and leaves
`CHANGELOG.md`, `REQUIRED_STOPS`, and the cluster-state fixtures alone, so a
release cut after it needs every step above as usual.

When the person asks for a build now, start the workflow on main:
`gh workflow run nightly.yml --ref main`. It builds only when main has
changed since the last nightly. A nightly runs no tests or checks of its
archives. If it publishes
nothing, its "Decide" step says why. Otherwise follow the `cli-tests.yml` run
on the branch `nightly` and give the person the release URL in
kix-run/kix-nightly.

Before the first nightly, or after changing the `kix-run-bump` app's access to kix-run/kix-nightly, rehearse:
`gh workflow run cli-tests.yml --ref main -f rehearse=0.0.1-nightly.202612190317`.
Its `rehearse-release` job uploads a draft to kix-run/kix-nightly and deletes
it. If `publish` fails for a nightly, run its failed jobs again. The run skips a
nightly that kix-run/kix-nightly already has, and pushes the tag last.

## Withdraw a release

Withdraw a release when it has a bug that can damage a cluster and users must
not install or deploy with it. Withdrawing a release leaves its files in
`kix-run/kix` and `kix-run/kix-releases` unchanged.

1. Make sure a newer, non-withdrawn release that fixes the problem is already
   in the release index, or cut one first. Every withdrawal entry must name
   that replacement version in `use`.
2. Add an entry to `web/releases/withdrawn.json`:
   `{ "version": "0.10.1", "reason": "it deletes Secrets on rollback", "use": "0.10.2" }`.
   Write `reason` as a plain clause that follows `Kix <version> was withdrawn
   because ...`, so a user can see what breaks and decide whether to upgrade.
   Do not include quotes, backslashes, braces, or newlines, because the install
   script parses `index.json` with `sed`.
3. Run `node --test 'web/scripts/*.test.mjs'`, open a pull request explaining
   why the release is being withdrawn, label it `no-changelog` (nothing in
   `cli/` or `kix/` changes, so add no change record), and merge it.
4. Wait for "Deploy site to Cloudflare Pages" to finish, then run
   `curl -s https://kix.run/releases/index.json | jq .withdrawn` and confirm
   the release appears in `.withdrawn` and is gone from `.releases` and
   `.latest`.
5. Tell the person what happens next: Kix and the install script stop selecting
   the withdrawn version immediately, and install it (with a warning) only when
   that exact version is requested. Installed copies block `kix deploy` and
   `kix rollback` as soon as they refresh the release index, within 24 hours at
   most. Users on that version can upgrade their projects with
   `kix upgrade --to <use>`. Announce the withdrawal where users will see it,
   such as in the release notes of `<use>`.

To reinstate a withdrawn release, remove its entry from
`web/releases/withdrawn.json` and merge a pull request.
