+++
kind = "added"
packages = ["harbor"]
+++
`harbor` takes `core.outsidePorts` and `jobservice.outsidePorts`, the TCP ports these two may reach outside the cluster under generated network policy. The default stays `[ 443 ]`. An empty list closes them, for a registry without replication, webhooks, proxy-cache projects, or an outside sign-in provider. Add a port for LDAP or a syslog server, in place of a platform intent.
