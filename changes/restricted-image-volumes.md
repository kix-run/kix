+++
kind = "fixed"
+++
Kix now accepts image volumes, such as those from `kix.mount.image`, at the Pod Security level `restricted`, as Kubernetes does since 1.33. Until now, a pod with an image volume needed `approve.volumeTypes = [ "image" ]`. The build now fails with that approval, because nothing needs it any more. Remove `"image"` from `approve.volumeTypes`, and remove `volumeTypes.image` from the `needs` of your own packages.
