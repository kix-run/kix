+++
kind = "added"
packages = ["experimental/envoy-gateway"]
+++
`envoy-gateway` adds a `listenerClientTrafficPolicies` option: `ClientTrafficPolicy` settings that differ on one listener, by listener name. Kix adds the settings of `clientTrafficPolicy` to them, and on an HTTPS listener those of `httpsClientTrafficPolicy`. With it, one host can require client certificates, or keep `//` in its paths, without a change for the other hosts on the Gateway.
