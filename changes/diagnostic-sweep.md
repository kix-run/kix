+++
kind = "changed"
packages = ["experimental/cert-manager", "experimental/cilium", "experimental/coredns", "experimental/descheduler", "experimental/envoy-gateway-controller", "experimental/ingress-nginx", "experimental/mayastor", "experimental/zfs-localpv"]
+++
Eight packages now accept scorecard findings that follow from how the upstream software works, so `kix check` prints fewer warnings and counts them as accepted. `kix check -v` lists each one with its reason. The findings are missing probes on containers that have no health endpoint (`cert-manager`, `mayastor`, `zfs-localpv`), a missing CPU limit where upstream sets none (`coredns`, `descheduler`, `envoy-gateway-controller`), the writable root filesystem of the `ingress-nginx` controller, and the port name `health` that the `cilium` chart gives two numbers. No manifest changes, apart from the Activation's `kix.run/built-via` annotation.
