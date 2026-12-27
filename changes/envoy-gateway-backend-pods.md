+++
kind = "added"
packages = ["experimental/envoy-gateway"]
library = ["kix.contracts.gateway"]
+++
An entry of `backendNamespaces` on `envoy-gateway` can name certain pods and ports, as `{ namespace; podSelector; ports; }`, so that the network policy lets the proxies reach only the backends they serve. The `gateway` contract publishes these entries in `backendPods`, and `kix.expose` fails evaluation for a Service that no entry covers.
