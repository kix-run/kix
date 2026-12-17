+++
kind = "silent"
+++
If upgrading raises `library.spreadWithoutDisruptionBudget` on a custom package, add a `PodDisruptionBudget` for that workload or remove its `topologySpreadConstraints` so Kix derives both. Built-in packages are not affected. Kix no longer generates an automatic `PodDisruptionBudget` for a multi-replica workload that sets its own `topologySpreadConstraints` when those constraints happen to match the ones Kix would derive.
