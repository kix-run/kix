+++
kind = "fixed"
packages = ["experimental/rabbitmq-cluster"]
+++
`rabbitmq-cluster` refuses a strategic-merge directive such as `$patch` in `extraSpec.override.statefulSet` at every availability level. Below `"node"` it passed the build, and the API server then refused the `RabbitmqCluster`, because the CRD has no field for it.
