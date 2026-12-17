+++
kind = "silent"
library = ["meta.roles"]
+++
If your cluster provides DNS through a custom package or `kix.mkImport` instance that does not claim the `dns` role, add `"dns"` to `meta.roles` on the package or `roles` on `kix.mkImport`. Built-in packages and flavors already claim the role and need no changes. Workloads now wait during deployment only for the active provider of the `dns` role; an instance named or aliased `dns` without that role no longer counts as the cluster's DNS provider, and builds without a `dns` role claimant warn that the cluster has no DNS instance.
