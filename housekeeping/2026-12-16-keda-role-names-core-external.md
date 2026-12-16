# 2026-12-16 · `kix/packages/experimental/keda/` · The vendored KEDA ClusterRole grants `external` in the core group, which has no such resource.

The rule grants nothing. KEDA's external metrics live in `external.metrics.k8s.io`, so the rule may be a leftover from upstream. The roles copied for cnpg-operator, keda, and datadog-operator also grant `configmaps/status`, `secrets/status`, or `leases/status`, which Kubernetes does not have. These come from upstream scaffolding and grant nothing either.
