+++
kind = "changed"
packages = ["cnpg-operator", "experimental/db-operator", "experimental/keda"]
+++
No configuration changes are needed. `cnpg-operator`, `db-operator`, and `keda` now declare their operator as the `controller` for every custom resource kind they define, and the first deploy after upgrading records that dependency for existing custom resources. When you prune custom resources together with their operator, Kix deletes the custom resources first and waits until they are gone before removing the operator. If a delete times out (`[K2794]`), Kix names the operator and reports whether it is ready.
