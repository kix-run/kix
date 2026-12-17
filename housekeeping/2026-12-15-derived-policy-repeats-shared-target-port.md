# 2026-12-15 · `kix/lib` network policy · Derived Cilium policies list the same port twice when two Service ports share one targetPort.

The vcluster Service maps both 443 and 10250 to 8443, and the derived policies `env-a-statefulset-env-a-egress` and `env-a-statefulset-env-a-to-env-a-ingress` list `port: '8443'` twice under `toPorts` (build `clusters/test-vcluster.nix`). Cilium accepts it, but the duplicate makes the policies harder to read and to compare.
