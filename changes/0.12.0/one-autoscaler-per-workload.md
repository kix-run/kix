+++
kind = "error"
id = "K9704"
permanent = true
+++
Keep at most one autoscaler (`HorizontalPodAutoscaler` or KEDA `ScaledObject`) per workload. Kix now stops the build when two or more autoscalers share the same `scaleTargetRef`, because multiple autoscalers overwrite each other's replica count. Because KEDA creates its own `HorizontalPodAutoscaler` for each `ScaledObject` at runtime, move any CPU or memory scaling rules into `cpu` or `memory` triggers on the `ScaledObject` instead of deploying a separate `HorizontalPodAutoscaler`.
