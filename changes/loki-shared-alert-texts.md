+++
kind = "changed"
packages = ["experimental/loki", "experimental/loki-microservices"]
+++
The alerts that `loki` and `loki-microservices` share now use the same wording, so some of their summaries and descriptions change. Only `LokiChunkFlushFailing` also changes when it fires, which its own entry describes. No pod restarts.
