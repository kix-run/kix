+++
kind = "error"
id = "K5209"
permanent = true
library = ["scope.rbac.group", "scope.rbac.core", "scope.rbac.sub"]
+++
In custom packages that build RBAC rules with `scope.rbac`, fix or remove any resource or subresource name rejected with `[K5209]` (for example, use `deployments` instead of `deployment` in API group `apps`). Because `scope.rbac.reconcile` adds a `status` subresource rule, replace it with `scope.rbac.full` or `scope.rbac.allow` on built-in resources that have no `status` subresource, such as `configmaps`. Built-in packages need no changes. `scope.rbac.group`, `scope.rbac.core`, and `scope.rbac.sub` now check resource and subresource names in built-in Kubernetes API groups and stop the build when a name does not exist in that group. Previously, Kix wrote unknown names into the rendered Role or ClusterRole; Kubernetes accepts them without error, so the rule granted no permissions and any workload that needed it failed at runtime with `"forbidden"`. Custom API groups and Roles from Helm charts or vendored files are not checked.
