# 2026-12-15 · `kix/packages/experimental/datadog-operator/rbac/` · The Datadog Operator's vendored ClusterRole reads and writes Secrets in every namespace, though the operator only works in its own.

The package vendors upstream's `ClusterRole/manager-role` from
`config/rbac/role.yaml` at v1.33.0 and binds it cluster-wide. Among its
73 rules:

- `""` configmaps, endpoints, events, pods, secrets, serviceaccounts, and
  services: create, delete, get, list, patch, update, and watch.
- `""` pods/exec and pods/eviction: create. With exec the operator can run
  a command in any pod in the cluster.
- `""` nodes/proxy and the other kubelet subresources: get. On a cluster
  without fine-grained kubelet authorization, nodes/proxy reaches every
  kubelet API, exec included.
- `rbac.authorization.k8s.io` clusterroles and clusterrolebindings:
  create, update, delete, and deletecollection, and the same on roles and
  rolebindings. With these the operator can bind any role it holds to any
  subject.
- `batch` jobs: delete. `batch` cronjobs, `autoscaling`
  horizontalpodautoscalers, and `datadoghq.com` watermarkpodautoscalers:
  patch.
- `karpenter.sh`: every kind, create, update, and delete.
- `admissionregistration.k8s.io` mutating and validating webhook
  configurations, and `apiregistration.k8s.io` apiservices: `*`.
- `datadoghq.com` pod autoscaler kinds: `*`, for controllers this package
  leaves off.

The package sets `WATCH_NAMESPACE` to the operator's own namespace, so it
writes Secrets and Services only there. The grant is still cluster-wide,
so a compromised operator pod can read every Secret in the cluster.

The role cannot simply be split. The operator writes ClusterRoles for the
agents, and the API server lets it grant only permissions it holds itself
at cluster scope. Those are what the agents read across the cluster
(nodes, pods, events, and the kubernetes_state_core kinds). The namespaced
writes (Secrets, ConfigMaps, Services, and RBAC objects for the agents) do
not have that constraint.

Narrowing it would take one of:

- A namespaced Role in the operator's namespace for the Secret, ConfigMap,
  Service, and ServiceAccount writes, with the ClusterRole keeping only
  the reads the agents' ClusterRoles need. Upstream generates the role
  from kubebuilder markers, so the vendoring script would have to split
  or filter its rules, and every release bump would need the split
  checked again.
- An upstream change that ships separate roles for an operator that
  watches one namespace.
- Dropping the rules for controllers the package never turns on (the
  admission and API service writes, the pod autoscaler kinds) by
  filtering the vendored file, with a check that the filter still matches
  after a bump.
