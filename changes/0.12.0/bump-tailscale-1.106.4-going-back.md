+++
kind = "silent"
packages = ["experimental/tailscale"]
+++
Going back from `tailscale` with operator 1.106.4 to an older package needs one manual step for each ProxyGroup. Tailscale says that an operator older than 1.106 cannot update the ProxyGroup StatefulSets that 1.106 creates, because Kubernetes does not let the `podManagementPolicy` field change. After you deploy the older package, run `kubectl delete statefulset <proxygroup-name> --namespace <operator-namespace> --cascade=orphan` for each ProxyGroup, so that the older operator recreates the StatefulSet and adopts the running pods. Upgrading needs no action.
