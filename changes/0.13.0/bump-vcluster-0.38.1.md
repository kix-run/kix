+++
kind = "security"
packages = ["experimental/vcluster"]
cve = ["CVE-2026-128085", "CVE-2026-78663"]
workaround = "Set `image.tag` to `0.38.1` and `kubernetesImage.tag` to `v1.36.8`, each with its digest, on the `vcluster` instance."
+++
`vcluster` now runs vCluster 0.38.1 (was 0.38.0), and the virtual cluster's Kubernetes image moves from v1.36.6 to v1.36.8, as upstream's default does. vCluster 0.38.1 builds with `go.opentelemetry.io/otel/sdk` v1.47.0, which fixes CVE-2026-128085, and Kubernetes v1.36.8 updates `golang.org/x/net` to fix CVE-2026-78663. The release also fixes syncer issues that let a tenant affect host objects. Tenant labels can no longer forge Helm release labels or point EndpointSlices at other pods on the host. The syncer skips host objects that belong to another virtual object, and the kubelet proxy allows node proxy subpaths only on an exact match. vCluster also writes credential files readable only by their owner. A virtual cluster now reports Kubernetes v1.36.8. The first deploy after you upgrade restarts the control plane pod once. Going back to 0.38.0 works by deploying the earlier release of the package.
