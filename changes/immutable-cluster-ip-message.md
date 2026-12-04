+++
kind = "fixed"
+++
`kix plan` now reports the Kubernetes error "may not change once set", such as when a Service changes to `clusterIP: None`, as a change to a field that cannot be updated (`immutable_field`), and says to delete and re-create the object. Before, it reported a general validation error. `kix deploy` still does not re-create such an object for you.
