+++
kind = "silent"
packages = ["harbor"]
+++
`harbor` no longer lets every pod reach the internet. Under enforced egress, core and jobservice keep TCP 443 to the world (sign-in, proxy cache, replication, webhooks), the registry keeps 443 only when `registry.settings` is set, and the portal and exporter reach nothing outside the cluster. Each open part's rule is the policy `<name>-<part>-outside`, which also holds the port of a bucket outside the cluster. The deploy still succeeds if a closed part needed the internet; that part then logs timeouts. To open a part again, add a platform intent to the cluster, for example `networkPolicy.platformIntents.harbor-registry-to-world = { namespace = "harbor"; podSelector."app.kubernetes.io/component" = "registry"; egress = [ { to = "world"; ports = [ { port = 443; protocol = "TCP"; } ]; } ]; };`, with your instance's namespace and the part's name (`core`, `portal`, `registry`, `jobservice`, or `exporter`).
