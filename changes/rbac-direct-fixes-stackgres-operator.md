+++
kind = "changed"
packages = ["experimental/stackgres-operator"]
+++
The `stackgres-operator` ClusterRole now grants only `get` and `list` on namespaces. It previously also granted `watch`, `create`, `update`, `patch`, `delete`, and `deletecollection`, which the operator does not use. You do not need to change anything.
