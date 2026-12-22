+++
kind = "changed"
packages = ["experimental/datadog-operator", "experimental/datadog-agent"]
+++
The `datadog-operator` ClusterRole adds `delete` on Jobs, `patch` on CronJobs, HorizontalPodAutoscalers, and WatermarkPodAutoscalers, and `list` and `watch` on the `resource.k8s.io` kinds ResourceClaim, ResourceSlice, and DeviceTaintRule and on `scheduling.run.ai` PodGroups. The Cluster Agent's ClusterRole for `kube-state-metrics` data adds `list` and `watch` on the same three `resource.k8s.io` kinds. Kix now warns when `k8sVersion` is newer than 1.36, the newest Kubernetes version upstream tests Datadog Operator 1.33.0 on.
