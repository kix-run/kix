+++
kind = "changed"
packages = ["experimental/cilium", "victoria-metrics-agent", "victoria-metrics-cluster"]
+++
At availability `node` and `zone`, two kinds of operator-rendered pods now get the spread, the PodDisruptionBudget, and the rollout without a surge pod that Kix derives for its own workloads. The first is the Cilium operator in the HelmChartConfig delivery (such as RKE2's `rke2-cilium`): `values.operator` now carries `topologySpreadConstraints` for the availability level and `podDisruptionBudget`, so at `zone` the operator is also spread across zones. The second is a `vminsert`, `vmselect`, `vmstorage`, or `vmagent` with `hpa` set in `extraSpec`: it now counts as autoscaled, as a workload without `spec.replicas` does, even with `replicaCount = 1`. Each such Deployment or StatefulSet rolls out once on the first deploy.
