+++
kind = "changed"
library = ["kix.cloudIdentity.annotationsFor"]
packages = ["cnpg-cluster", "experimental/stackgres-cluster"]
+++
`kix.cloudIdentity.annotationsFor` now returns `requires`, which holds the root of the instance that provides the cluster's `cloudIdentity` role. Add it to the custom resource's `requires` so the resource waits for a cloud identity webhook that Kix deploys, as `bind` already makes a ServiceAccount wait. `cnpg-cluster` and `stackgres-cluster` do this. With a cloud identity in their storage credentials, the `Cluster` or `SGCluster` now records that dependency, so the first deploy after the upgrade applies it again.
