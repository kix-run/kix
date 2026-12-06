+++
kind = "added"
id = "K2805"
packages = ["cnpg-cluster", "experimental/cnpg-database", "experimental/cnpg-pooler"]
+++
`cnpg-cluster` has a new `extensions` option that mounts PostgreSQL extensions from their own images, such as CloudNativePG's `ghcr.io/cloudnative-pg/pgvector`, through `spec.postgresql.extensions`. Each entry gives the extension's `name`, its `image` pinned by tag and digest, and the `version` the image ships. A `cnpg-database` on the cluster creates the extension at that version, so the operator updates it after a new image, and Kix checks the version against the ranges that applications request when it builds. Extension images need PostgreSQL 18 or newer, Kubernetes image volumes (on by default from 1.35, or 1.33 and 1.34 with the `ImageVolume` feature gate), and containerd 2.1 or CRI-O 1.31 or newer. The build refuses an older PostgreSQL, or a cluster whose `k8sVersion` is older than 1.33, with `[K2805]`. Existing clusters do not change.
