+++
kind = "fixed"
packages = ["experimental/mayastor"]
+++
`kubectl mayastor` and `kubectl openebs mayastor` of Mayastor 2.12 work again with a `mayastor` instance. They connect to a Service port named `https`, which the package did not offer, and ended with `No port found in pod`. The REST API's Service now has the port `https` (8080) beside `http` (8081). The certificate on it is built into Mayastor and signed by nobody, so use `http` for programs in the cluster, as before. The next deploy replaces the `api-rest` pods.
