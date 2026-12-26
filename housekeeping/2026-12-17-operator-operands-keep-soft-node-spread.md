# 2026-12-17 · `kix/packages/experimental/{kubevirt,cdi}` · The KubeVirt and CDI operators place their replicas themselves, so a drain can leave two on one node for good.

virt-operator runs `virt-api` and `virt-controller` (and `virt-exportproxy`),
and cdi-operator runs `cdi-apiserver`, `cdi-deployment`, and
`cdi-uploadproxy`, each as a Deployment with two replicas at `node` and
`zone`. Kix derives no spread, budget, or rollout strategy for them. Their
operators' placement was not read (no operator source is vendored), and is
believed to be preferred hostname anti-affinity. None of them holds a quorum.

Two routes, neither checked against a running operator:
- `infra.nodePlacement.affinity` (KubeVirt) and `infra.affinity` (CDI) take one
  affinity for every infra component. A required anti-affinity term needs
  `matchLabelKeys = [ "kubevirt.io" ]` (KubeVirt's CRD accepts it) so that
  each component avoids only itself. The virt-template pods carry
  `app.kubernetes.io/name` and no `kubevirt.io` label, so the term would
  match every virt-handler pod for them and leave them unschedulable.
- `customizeComponents.patches` (both CRDs) can patch each Deployment with
  Kix's spread and a `maxSurge = 0` strategy. A patch the operator cannot
  apply stops its reconcile, so this needs a run on a cluster.
