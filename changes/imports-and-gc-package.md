+++
kind = "note"
state = true
cli = ["kix plan"]
+++
No configuration changes are needed. After you deploy to a cluster with this version, upgrade Kix everywhere else you run commands against that cluster, including CI and the Kix operator. The first deploy that changes the cluster or active build updates the `packageinstancerevisions.kix.run` CustomResourceDefinition and writes `PackageInstanceRevision` resources (`spec.format: 3`) under new names, without reapplying unchanged workloads. Older versions of Kix cannot read format `3` revisions: `kix plan`, `kix deploy`, `kix rollback`, `kix gc`, and the Kix operator stop with an error asking you to upgrade Kix, while `kix status` warns and shows the objects it could read.

When the deployed build is not in Kix's local store (such as in CI or on another machine), `kix plan` and `kix plan --read-only` now show which fields changed on a modified `kix.mkImport`, `scope.mkSecretRef`, `scope.mkServiceRef`, or `scope.mkCRDRef` instead of listing it as added. Format `3` revisions store each import marker's manifest in `spec.imports[].manifest`. Markers hold only metadata and resource or Secret key names, so Secret values are never stored in revisions. If the active revision was written by an earlier version of Kix without `spec.imports[].manifest`, `kix plan` still reports a modified marker as changed, with `(old content not recorded)` as the old value at `$`.
