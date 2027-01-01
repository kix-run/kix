+++
kind = "fixed"
packages = ["experimental/mayastor"]
+++
`kubectl mayastor` now finds the REST API of a `mayastor` instance by itself. The plugin looks for a Service with the label `app=api-rest`, which the package did not set, so every command needed `--rest`. Name the namespace of the instance with `-n`.
