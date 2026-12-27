+++
kind = "added"
packages = ["kube-state-metrics"]
+++
`kube-state-metrics` takes `customResources`, which adds your own metrics from the fields of any custom resource, written as in kube-state-metrics' custom resource configuration. Kix writes them into the configuration that already holds `kix_custom_resource_ready`, and allows `list` and `watch` on their kinds. Before, this needed a file in `extraArgs` that replaced the ready series, or a second kube-state-metrics.
