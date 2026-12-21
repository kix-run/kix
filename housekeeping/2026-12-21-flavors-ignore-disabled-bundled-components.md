# 2026-12-21 · `kix/lib/flavors/{k3s,rke2}.nix` · The k3s and rke2 flavors keep network policy rules for bundled components that the server config disables.

With network policy on, both flavors declare rules for metrics-server, Traefik, and other bundled components without knowing whether the server runs them. Only the CoreDNS rules follow a setting, `cluster.roles.dns.binding`. Traefik and RKE2's ingress-nginx have no role, so a cluster definition has no setting that says they are off. The k3s Traefik rules select `app.kubernetes.io/name: traefik` in `kube-system`, which is also the label of Kix's own `traefik` package. An instance of it there gets ingress from outside the cluster on ports 8000 and 8443, and egress to every pod and node.

`cluster.flavor.rke2.cni` shows one way to copy a setting from the server config. The server's `disable` list has no such option.
