+++
kind = "fixed"
library = ["kix.flavors.k3s"]
+++
When `networkPolicy.enable = true` on `kix.flavors.k3s`, Kix now generates network policies in `kube-system` (via `networkPolicy.platformIntents`) allowing traffic for k3s's built-in components: CoreDNS, `local-path-provisioner`, `metrics-server`, Traefik, and Traefik's `helm-install` Jobs (`traefik` and `traefik-crd`). Previously, default deny blocked those pods: CoreDNS could not reach the API server and never became ready, `local-path-provisioner` crashed and left PersistentVolumeClaims unbound, and Traefik's `helm-install` Jobs could not download the chart.
