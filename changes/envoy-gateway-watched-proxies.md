+++
kind = "changed"
packages = ["experimental/envoy-gateway-controller"]
+++
With `watchNamespaces` set on `envoy-gateway-controller`, the controller's network policy admits Envoy proxies from the watched namespaces only. Before, it admitted proxies from every namespace. Every Gateway of the controller is in a watched namespace, so its proxies still connect.
