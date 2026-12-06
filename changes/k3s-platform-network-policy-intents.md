+++
kind = "fixed"
library = ["kix.flavors.k3s"]
+++
On `k3s` clusters with `networkPolicy.enable = true`, the components k3s installs in `kube-system` now keep working under default deny. Before, CoreDNS could not reach the API server and never became ready, `local-path-provisioner` crashed so no PersistentVolumeClaim was bound, and the `helm-install` Jobs for Traefik could not download the chart. `kix.flavors.k3s` now declares platform network policy intents for CoreDNS, `local-path-provisioner`, `metrics-server`, Traefik, and Traefik's `helm-install` Jobs, as `kix.flavors.kind` and `kix.flavors.rke2` do for their own components.
