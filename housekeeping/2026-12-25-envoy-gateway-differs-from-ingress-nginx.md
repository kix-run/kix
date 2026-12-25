# 2026-12-25 · `kix/packages/experimental/envoy-gateway` · A project that moves from ingress-nginx meets differences that the package does not cover.

All of this was measured on kind with Envoy Gateway 1.10.1.

**What the package cannot do yet**

- Limit the proxies' egress to named namespaces. Today it is every pod.
