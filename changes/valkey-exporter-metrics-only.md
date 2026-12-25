+++
kind = "security"
packages = ["valkey"]
workaround = "set `metrics.extraArgs = [ \"--disable-scrape-endpoint\" ]` on each `valkey` instance."
+++
The metrics exporter of `valkey` now serves only the metrics of its own pod, on `/metrics`. Its `/scrape` endpoint, which reads the server that a request names, is off. If you use that endpoint, turn it on with `metrics.extraArgs = [ "--disable-scrape-endpoint=false" ]`.
