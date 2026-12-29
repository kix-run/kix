+++
kind = "silent"
packages = ["experimental/prometheus-default-rules"]
+++

In `prometheus-default-rules`, the critical alerts `KubeAPIDown`, `KubeControllerManagerDown`, `KubeProxyDown`, and `KubeSchedulerDown` fire only when monitoring has no target for the component at all. When the targets exist and none of them answers, only the warning `TargetDown` fires now. This is how the kube-prometheus-stack chart 84.5.0 defines them. To be alerted at `critical` in both cases, as before, set the old expression, such as `ruleOverrides.KubeAPIDown.expr = "absent(up{job=\"apiserver\"} == 1)"`.
