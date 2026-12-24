# 2026-12-24 · `cli/kix/src/cluster/data_version.rs` · Kix says nothing when a build goes back to a version from before `dataVersion`.

Harbor runs 2.16.0, and its Deployment has the data version 2.16.0. A
rollback or a bundle from a Kix 0.14 project has Harbor 2.15.5 and no data
version, so `OlderDataVersion::of` returns `None` and Kix deploys it without
a word. Harbor 2.15.5 then fails to start on the migrated database. This is
the first way back that someone tries when an upgrade goes wrong. The
reference page for `dataVersion` says so, but `kix plan`, `kix deploy`, and
`kix rollback` do not.

A refusal would also stop the harmless way back, from Harbor 2.15.5 on
Kix 0.15 to Harbor 2.15.5 on Kix 0.14, because that build has no data version
either. Seen while testing the way back from 0.15.0 on 2026-12-24.
