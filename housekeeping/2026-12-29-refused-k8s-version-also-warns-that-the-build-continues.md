# 2026-12-29 · `kix/lib/meta.nix` · A cluster that a package refuses for its Kubernetes version also gets a warning that the build continues.

`meta.k8s` can hold a hard range, which refuses a cluster, and the range that
upstream supports, which only warns. `checkMetaStatic` checks the two apart.
When `k8sVersion` is outside both, the build stops with the error of the hard
range, and the warning beside it says "Kix knows of no failure on Kubernetes
<version>, so the build continues."

Leave the warning out when the hard range already refuses the version.
