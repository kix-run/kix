+++
kind = "fixed"
packages = ["experimental/mayastor"]
+++
`kubectl mayastor` and `kubectl openebs mayastor` of Mayastor 2.12 work again with a `mayastor` instance. They look for a pod with the label `app=api-rest` and a Service port named `https`. The package had neither, and they ended with `No pod 'app=api-rest' available` or `No port found in pod`. The pods of the REST API now have the label, and its Service has the port `https` (8080) beside `http` (8081). The certificate on it is built into Mayastor and signed by nobody, so use `http` for programs in the cluster, as before. The next deploy replaces the `api-rest` pods.
