+++
kind = "silent"
packages = ["experimental/prometheus-default-rules"]
+++

In `prometheus-default-rules`, the critical alerts `KubeAPIDown`, `KubeControllerManagerDown`, `KubeProxyDown`, and `KubeSchedulerDown` fire only when monitoring has no target for the component at all. When the targets exist and none of them answers, only the warning `TargetDown` fires now. `KubeletDown` changes too: it compares the kubelets with the nodes that kube-state-metrics reports. It no longer fires while the figures of kube-state-metrics are missing, and it fires once for each value of the label `cluster`. This is how the kube-prometheus-stack chart 84.5.0 defines these alerts. To keep the old behavior, set the old expression, such as `ruleOverrides.KubeAPIDown.expr = "absent(up{job=\"apiserver\"} == 1)"`.
