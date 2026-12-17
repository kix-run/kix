+++
kind = "error"
id = "K5007"
packages = ["experimental/tailscale"]
permanent = true
+++
Call `out.mkBackendPolicy` and `out.mkIngress` on `tailscale` only from an instance in the same namespace as the target `Service`. Both builders now fail the build with `[K5007]` when passed a `Service` from another namespace. Previously, they created the ingress network policy in the calling instance's namespace, where it could not match pods in the `Service`'s namespace, leaving the backend unreachable from Tailscale proxies when ingress network policies were enforced.
