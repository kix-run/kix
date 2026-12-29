+++
kind = "added"
packages = ["experimental/envoy-gateway"]
+++
`envoy-gateway` adds a `backendTrafficPolicy` option, the spec of an Envoy Gateway `BackendTrafficPolicy` for every route on the Gateway. It holds settings such as time limits, retries, and load balancing. A new `httpsClientTrafficPolicy` option holds the `ClientTrafficPolicy` settings that differ on the HTTPS listeners, and Kix adds the settings of `clientTrafficPolicy` to them. With both, the Gateway can set `X-Forwarded-Proto` to `http` or `https` by listener, so that a client outside `trustedCIDRs` cannot forge it.
