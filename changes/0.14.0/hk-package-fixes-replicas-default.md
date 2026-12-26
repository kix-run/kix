+++
kind = "fixed"
packages = ["experimental/traefik", "experimental/ingress-nginx"]
+++
The option reference for `replicas` in `traefik` and `ingress-nginx` now gives the real default at availability `zone`, which is 2 replicas. It said 3 before. The number of replicas that Kix deploys has not changed.
