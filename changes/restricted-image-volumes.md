+++
kind = "error"
id = "K3522"
permanent = true
+++
Remove `"image"` from `approve.volumeTypes`, and `volumeTypes.image` from the `needs` of the workloads in your own packages. The build now fails with `[K3522]` while they are there, because Kix accepts image volumes at the Pod Security level `restricted`, as Kubernetes does since 1.33, and nothing needs the approval any more.
