+++
kind = "error"
id = "K9704"
+++
The build now fails when a HorizontalPodAutoscaler and a KEDA ScaledObject, or two of either, scale the same workload. The two would fight over the workload's replicas, and KEDA's admission webhook refuses the pair only while it is answering. Keep one autoscaler per workload.
