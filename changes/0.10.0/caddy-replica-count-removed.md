+++
kind = "error"
packages = ["experimental/caddy"]
id = "K6965"
remove-in = "0.11"
removed = true
+++
`caddy` no longer takes `replicaCount`. Set `replicas` instead. A build that
sets `replicaCount` fails with an error that names `replicas`.
