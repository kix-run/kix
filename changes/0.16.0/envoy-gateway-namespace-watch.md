+++
kind = "added"
packages = ["experimental/envoy-gateway-controller", "experimental/envoy-gateway"]
+++
`envoy-gateway-controller` adds a `watchNamespaces` option. With a list of namespaces, the controller watches only those and its own, the ClusterRole keeps only the cluster-scoped kinds, and each watched namespace gets a Role with the read rules, so the controller can no longer read Secrets elsewhere in the cluster. The controller's network policy then admits proxies from those namespaces only. When the list grows, the new Roles are applied before the controller's configuration. The default, `null`, watches every namespace as before. `envoy-gateway` refuses to build in a namespace the controller does not watch.
