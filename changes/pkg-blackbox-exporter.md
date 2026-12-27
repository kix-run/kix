+++
kind = "added"
packages = ["experimental/blackbox-exporter"]
+++
New package `packages.experimental.blackbox-exporter` probes addresses over HTTP, TCP, TLS, DNS, and gRPC. Each entry of `probes` becomes a scrape with a `probe` label, and with a `prometheus` dependency three alerts come along: an address stopped answering, its certificate ends within `certificateWarnDays`, and a probe gives no result. `hostname` asks an address inside the cluster for a public name, which shows the certificate behind a CDN.
