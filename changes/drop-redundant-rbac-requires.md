+++
kind = "note"
packages = ["experimental/mayastor", "experimental/external-secrets"]
+++
No action is needed. On the first deploy after upgrading, Kix updates the dependencies recorded in the `PackageInstanceRevision` resources for `mayastor` and `external-secrets` instances. Kix does not modify any resources those packages deploy, restart pods, or rerun the `external-secrets` webhook check Job. Workloads in `mayastor` and the `external-secrets` webhook check Job no longer list their own `RoleBinding` and `ClusterRoleBinding` entries in `kix.run/depends-on` because Kix already applies a workload's `ServiceAccount` bindings before deploying the workload, so deploy order is unchanged.
