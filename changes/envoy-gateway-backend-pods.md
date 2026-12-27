+++
kind = "added"
packages = ["experimental/envoy-gateway", "experimental/envoy-gateway-controller"]
library = ["kix.expose"]
+++
`envoy-gateway` adds a `backendPods` option. With a list, the network policy lets the proxies reach only the pods it names, the cluster's DNS, and the Envoy Gateway controller. An entry is the name of a namespace, for all its pods, or `{ namespace; podSelector; ports; }`. The default, `null`, lets them reach every pod as before. `kix.expose` fails evaluation for an application with a Service that no entry covers.
