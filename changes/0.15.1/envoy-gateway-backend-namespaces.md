+++
kind = "added"
packages = ["experimental/envoy-gateway", "experimental/envoy-gateway-controller"]
library = ["kix.expose", "kix.contracts.gateway"]
+++
`envoy-gateway` adds a `backendNamespaces` option. With a list of namespaces, the network policy lets the proxies reach only the pods in those namespaces, the cluster's DNS, and the Envoy Gateway controller. The default, `null`, lets them reach every pod as before. `kix.expose` fails evaluation for an application in a namespace the list leaves out. A gateway package or import can publish the same limit as `out.backendNamespaces` in `kix.contracts.gateway`.
