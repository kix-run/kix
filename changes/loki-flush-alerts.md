+++
kind = "changed"
packages = ["experimental/loki", "experimental/loki-microservices"]
+++
The alert `LokiChunkFlushFailing` no longer fires when the store fails for a few minutes and Loki then writes every chunk. It now fires for one pod, when more than half of that pod's chunk writes have failed for 30 minutes. A new alert, `LokiChunkFlushStuck`, fires when a pod's chunk writes keep failing for 2 hours while others succeed, for example because the bucket refuses one chunk every time. With several pods, and always in `loki-microservices`, both alerts have a `pod` label, so check any silence or route that matches `LokiChunkFlushFailing` by its full set of labels.
