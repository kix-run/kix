+++
kind = "error"
id = "K5209"
permanent = true
library = ["scope.rbac.group", "scope.rbac.core", "scope.rbac.sub"]
+++
If a custom package builds RBAC rules with `scope.rbac`, fix or remove any rule that names a nonexistent resource or subresource in a built-in Kubernetes API group (for example, change `deployment` to `deployments` in `apps`, or `pods/logs` to `pods/log`). If a rule calls `scope.rbac.reconcile` on a built-in resource that has no `status` subresource (such as `configmaps` or `secrets`), switch to `scope.rbac.allow` or `scope.rbac.full`, because `reconcile` adds a `status` rule. Clusters that use only built-in packages need no changes. `scope.rbac.group`, `scope.rbac.core`, and `scope.rbac.sub` now check resource and subresource names in built-in API groups and stop the build with `[K5209]` when a name does not exist. Previously, Kix wrote unknown names into the `Role` or `ClusterRole`. Because Kubernetes accepts unknown names in RBAC rules, those rules granted no permissions and workloads that needed them failed at runtime with `"forbidden"`. Kix does not check custom API groups or RBAC rules from Helm charts and vendored manifests.
