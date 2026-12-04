+++
kind = "note"
packages = ["experimental/mayastor", "experimental/external-secrets"]
+++
No action is needed. On the first deploy after upgrading, Kix updates the dependencies recorded in the revisions of the `mayastor` and `external-secrets` instances. It changes none of the objects these packages deploy, restarts no pods, and does not rerun the `external-secrets` webhook check Job. Workloads in `mayastor` and the `external-secrets` webhook check Job no longer list their own `RoleBinding` and `ClusterRoleBinding` entries in `kix.run/depends-on` because Kix already applies a workload's `ServiceAccount` bindings before deploying the workload, so deploy order is unchanged.
