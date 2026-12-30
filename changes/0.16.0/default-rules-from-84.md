+++
kind = "fixed"
packages = ["experimental/prometheus-default-rules"]
+++

The rules in `prometheus-default-rules` are now those of the kube-prometheus-stack chart 84.5.0, the version the package named. They were those of 71.2.0. `KubeStatefulSetUpdateNotRolledOut` can fire now: its old expression never matched. `KubePdbNotEnoughHealthyPods` is new, and warns when a PodDisruptionBudget has had fewer healthy pods than it wants for 15 minutes. `KubePodNotReady` no longer counts pods in phase `Failed`, `KubeHpaMaxedOut` skips autoscalers whose minimum and maximum are equal, and `KubeCPUOvercommit` and `KubeMemoryOvercommit` can now fire on a cluster of one node. The recording rules `cluster_quantile:scheduler_e2e_scheduling_duration_seconds:histogram_quantile` and `cluster_quantile:scheduler_binding_duration_seconds:histogram_quantile` are gone, as they are from the chart.
