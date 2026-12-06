+++
kind = "added"
id = "K2805"
packages = ["cnpg-cluster", "experimental/cnpg-database", "experimental/cnpg-pooler"]
+++
Existing clusters need no changes. `cnpg-cluster` adds an `extensions` option (`spec.postgresql.extensions`) to mount PostgreSQL extensions from separate container images, such as `ghcr.io/cloudnative-pg/pgvector`. Each entry sets `name`, `image` (`repository`, `tag`, and optional `digest`), and `version`. Any `cnpg-database` connected to the cluster (directly or through `cnpg-pooler`) installs enabled extensions at that `version`, and Kix checks `version` against requested version ranges at build time. When you update `image` and `version`, CloudNativePG restarts the PostgreSQL pods and updates the extension in each database automatically. Because Kix can see the `Cluster` as ready before the pods begin restarting, the first `kix deploy` after an extension upgrade can time out waiting for the `Database`. CloudNativePG still finishes the update on the cluster, so run `kix deploy` again once the pods have restarted.

Extension images require PostgreSQL 18 or newer, Kubernetes image volumes (enabled by default in Kubernetes 1.35 and newer, or behind the `ImageVolume` feature gate on the API server and kubelets in 1.33 and 1.34), and containerd 2.1 or newer (or CRI-O 1.31 or newer) on each node. Kix stops the build with `[K2805]` if `image.tag` is older than PostgreSQL 18 or `k8sVersion` is older than 1.33, and emits warning `package.cnpg-cluster.imageVolumeFeatureGate` when `k8sVersion` is 1.33 or 1.34.
