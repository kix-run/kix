+++
kind = "error"
id = "K9704"
+++
Keep at most one autoscaler (`HorizontalPodAutoscaler` or KEDA `ScaledObject`) per target workload. Kix now stops the build when two or more autoscalers share the same `scaleTargetRef`, because multiple autoscalers overwrite each other's replica count (a `ScaledObject` creates its own `HorizontalPodAutoscaler` at runtime, so move any CPU or memory rules into `cpu` or `memory` triggers on the `ScaledObject`).
