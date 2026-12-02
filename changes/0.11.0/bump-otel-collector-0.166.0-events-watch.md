+++
kind = "fixed"
packages = ["experimental/otel-collector"]
+++
With `events.enabled`, `otel-collector` keeps watching Kubernetes Events when the API server closes the watch. Before, the collector stopped watching for good, so new Events stopped reaching the pod log until the collector pod restarted.
