+++
kind = "changed"
+++
The PodDisruptionBudget Kix derives for a Deployment or StatefulSet now sets `unhealthyPodEvictionPolicy: AlwaysAllow`, so a drain can evict a pod that is running but not ready. Such a pod adds nothing to the workload's availability, and before this it could use up the budget and stop the drain of its own node. Budgets that packages write themselves are unchanged.
