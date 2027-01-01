+++
kind = "changed"
packages = ["experimental/openbao"]
+++
The reconcile Job of `openbao` deletes a policy or Kubernetes auth role from OpenBao when it is removed from the configuration. Before, it stayed, and programs could go on signing in with the role. This works for those that the Job writes from this version on. What was removed earlier, or made by hand, stays: the Job's log lists it, and `bao delete auth/kubernetes/role/<name>` deletes a role.
