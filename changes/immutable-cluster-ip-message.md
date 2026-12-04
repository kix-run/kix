+++
kind = "fixed"
+++
`kix plan` and `kix deploy` now treat Kubernetes `"may not change once set"` errors, such as changing a Service to `clusterIP: None`, as immutable field changes instead of generic validation errors. `kix plan` now reports that the object must be deleted and recreated (`immutable_field`).
