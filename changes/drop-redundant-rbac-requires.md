+++
kind = "note"
packages = ["experimental/mayastor", "experimental/external-secrets"]
+++
No action is needed. On the first deploy after upgrading, Kix updates the `kix.run/depends-on` annotation on affected `mayastor` and `external-secrets` resources (and resources that depend on them), without restarting pods or rerunning the `external-secrets` webhook check Job. Workloads in `mayastor` and the `external-secrets` webhook check Job no longer list their own `RoleBinding` and `ClusterRoleBinding` entries in `kix.run/depends-on` because Kix already applies a workload's `ServiceAccount` bindings before deploying the workload, so deploy order is unchanged.
