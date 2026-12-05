# 2026-12-05 · `kix/packages/experimental` · Six packages leave out a default limit on purpose, and `reliability.hasMemoryLimit` or `reliability.hasCpuLimit` still warns for each.

ingress-nginx, metrics-server, traefik, and velero's node-agent set no
default memory limit, and each says why in a comment or an option
description. external-dns and plausible set no CPU limit, and their
comments give the package's own reason and name no upstream source. None of
the six has an `accept` entry. An entry for the first four would hide a
missing memory limit from the cluster admin by default. An entry for the
last two would have no upstream fact or upstream manifest as its reason.
`kix check homelab-kind` shows the ingress-nginx one.
