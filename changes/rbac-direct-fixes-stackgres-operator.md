+++
kind = "changed"
packages = ["experimental/stackgres-operator"]
+++
No action is needed. The `stackgres-operator` `ClusterRole` now grants only `get` and `list` on `namespaces`. Previously, it also granted `watch`, `create`, `update`, `patch`, `delete`, and `deletecollection`, which the operator does not use.
