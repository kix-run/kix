# 2026-11-30 · `kix/packages/experimental/traefik` · The package refuses TCP listeners that Traefik 3.8 can now serve.

Traefik 3.8 serves TCPRoute from the standard channel, and the package already
requires the TCPRoute CRD and grants Traefik read access to it. The package
still refuses `protocol = "TCP"` listeners, and under network policy it opens
only ports 80 and 443. A user who wants a TCP route through Traefik has no way
to get one.
