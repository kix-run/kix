+++
kind = "changed"
packages = ["experimental/otel-collector"]
+++
With `events.enabled`, `otel-collector` no longer writes a watch error other than 410 Gone to the pod log as an Event. It logs the error at warn level in its own log instead, so queries and alerts that match those records find fewer lines.
