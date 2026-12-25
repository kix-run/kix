# 2026-12-25 · `kix/packages/experimental/envoy-gateway` · A project that moves from ingress-nginx meets differences that the package does not cover.

All of this was measured on kind with Envoy Gateway 1.10.1.

**What the package cannot do yet**

- Leave an HTTP listener out of `httpsRedirect`, for devices that speak only
  plain HTTP. Two HTTP listeners then share port 80, and Envoy Gateway refuses
  a ClientTrafficPolicy with `sectionName` for them (`Accepted=False`). They
  fall back to the defaults without an error from Kix. Only a policy on the
  whole Gateway reaches them.
- Limit the proxies' egress to named namespaces. Today it is every pod.
