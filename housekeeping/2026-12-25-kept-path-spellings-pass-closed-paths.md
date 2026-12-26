# 2026-12-25 · `kix/packages/experimental/envoy-gateway` · Two path settings on a Gateway open the paths that a package closes, and the build says nothing.

With `path.escapedSlashesAction = "KeepUnchanged"` or
`path.disableMergeSlashes = true` in `clientTrafficPolicy` or
`httpsClientTrafficPolicy`, Envoy compares `//metrics` as written. `glitchtip`
with `metrics.enabled` redirects `/metrics` on its route, so `//metrics` then
reaches the application and can show the metrics page. On kind with Envoy Gateway
1.10.1 and with nginx as the application, `/%2Fmetrics` and `/x/..%2Fmetrics` did
the same. The pull-only address of `harbor` also selects by path. The guide and the option description warn about
it. The build cannot, because the `gateway` contract does not say how the Gateway
reads a path, and `kix.expose` does not know which rules close one.
