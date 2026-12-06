+++
kind = "changed"
library = ["kix.cloudIdentity.annotationsFor"]
packages = ["cnpg-cluster", "experimental/stackgres-cluster"]
+++
If you write custom packages that call `kix.cloudIdentity.annotationsFor`, pass its new `requires` attribute to your custom resource's `requires` argument. Kix then deploys any in-cluster cloud identity webhook before applying the custom resource (`requires` is `[ ]` when `identity` is `null`). Built-in packages need no changes. `cnpg-cluster` and `experimental/stackgres-cluster` now pass `requires` automatically, so when they use a cloud identity for storage credentials, the first deploy after upgrading reapplies the `Cluster` or `SGCluster` object to update its `kix.run/depends-on` annotation.
