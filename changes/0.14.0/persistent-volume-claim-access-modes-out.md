+++
kind = "added"
packages = ["persistent-volume-claim"]
+++
No configuration changes are needed. The `persistent-volume-claim` package now exposes `out.accessModes` as a space-separated string of the claim's access modes, allowing consumer packages to check whether pods on multiple nodes can mount the volume.
