+++
kind = "added"
packages = ["experimental/otel-collector"]
+++
`otel-collector` can add the names of the sending pod, its namespace, its Deployment, StatefulSet, or DaemonSet, and its node to the traces, metrics, and logs of its built-in pipelines. Set `kubernetesAttributes.enabled = true`. The collector may then read the pods of every namespace, or only those of its own with `kubernetesAttributes.ownNamespaceOnly = true`. A pipeline in `settings` gets the names when its `processors` lists `k8s_attributes`. Two more pipelines are new: `deps.otlpLogs` sends the logs it receives to a Loki, and `prometheusExporter.enabled = true` serves the metrics it receives for Prometheus to scrape. With `prometheusExporter.enabled`, a gateway runs one pod.
