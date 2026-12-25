# 2026-12-25 · `kix/packages/experimental/envoy-gateway` · HTTP/3 cannot reach the proxies under network policy.

`clientTrafficPolicy.http3 = { }` makes Envoy Gateway add a UDP port for each
HTTPS listener to the proxies' Service. `frontDoorPorts` in `default.nix`
opens UDP only for a listener whose protocol is `UDP`, so the policy
`<instance>-proxy-ingress` drops the HTTP/3 packets and clients stay on
HTTP/2. Kix gives no warning. Read from the code, not tried on a cluster.
