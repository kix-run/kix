+++
kind = "security"
packages = ["experimental/tailscale"]
+++
`tailscale` now runs the Tailscale Kubernetes operator 1.106.4 instead of 1.104.7, with the 1.106.4 proxy, k8s-proxy, nameserver, and recorder images. This fixes TS-2026-019, where a local process on the pod or host of a `kube-apiserver` ProxyGroup could pass a forged source address to the proxy's localhost listener and act on the API server as any tailnet node. The ProxyGroups this package builds take their image from `operandImages.k8s-proxy`, so they get the fix when the operator moves them to the new image. A ProxyClass that sets its own image must name `tailscale/k8s-proxy` 1.106.3 or later. The first deploy restarts each proxy pod once, and the operator recreates each ProxyGroup StatefulSet once while its pods keep running.
