+++
kind = "note"
packages = ["experimental/mayastor", "experimental/external-secrets"]
+++
The `mayastor` workloads and the `external-secrets` webhook check Job no longer list their own RoleBindings and ClusterRoleBindings in `kix.run/depends-on`. Kix already makes every workload wait for the bindings of its ServiceAccount, so the deploy order does not change. The first deploy after the upgrade applies these objects again with the shorter annotation.
