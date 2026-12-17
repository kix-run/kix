+++
kind = "error"
id = "K1515"
permanent = true
library = ["meta.roles", "meta.scope", "kix.mkImport"]
+++
If a custom package sets both `meta.roles` and `meta.scope = "namespace"`, remove `meta.scope = "namespace"` or remove the role from `meta.roles`. If a `kix.mkImport` call sets both `roles` and `scope = "namespace"`, remove `scope = "namespace"` or remove the role from `roles`. Built-in packages need no changes. Kix now rejects this combination with `[K1515]` because a cluster role serves every namespace and cannot be limited to one namespace. Previously, the instance still acted as the cluster's role provider across all namespaces (for example, ordering workloads in every namespace after a `"dns"` provider) while `scope = "namespace"` blocked other namespaces from depending on it.
