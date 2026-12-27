+++
kind = "added"
library = ["kix.mount"]
+++
`kix.mount.image` mounts the files of a container image into a workload, read-only, with `kix.withMounts` like the other `kix.mount` helpers. `kix list images` and `kix compliance sbom` now include the images of such volumes. Image volumes need Kubernetes 1.35, or 1.33 with the `ImageVolume` feature gate.
