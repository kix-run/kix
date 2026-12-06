+++
kind = "fixed"
+++
When Kubernetes rejects an update with `"may not change once set"` (such as changing a Service to `clusterIP: None`), `kix plan` and `kix deploy` now report an immutable field change (`immutable_field` in JSON) instead of a generic validation error. Kix tells you to delete and recreate the object; `kix deploy` does not recreate it automatically.
