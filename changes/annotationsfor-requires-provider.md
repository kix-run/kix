+++
kind = "changed"
library = ["kix.cloudIdentity.annotationsFor"]
packages = ["cnpg-cluster", "experimental/stackgres-cluster"]
+++
If your own package calls `kix.cloudIdentity.annotationsFor`, pass the returned `requires` list to your custom resource's `requires` argument (`requires` holds the cloud identity provider when `identity` is set, and `[ ]` when `identity` is `null`). Custom resources then wait for any Kix-deployed cloud identity webhook before applying, matching how `bind` orders a `ServiceAccount`. `cnpg-cluster` and `experimental/stackgres-cluster` now include this dependency; when they use a cloud identity for storage credentials, the first deploy after upgrading reapplies the `Cluster` or `SGCluster` object to update its dependency metadata.
