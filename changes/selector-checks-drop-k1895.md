+++
kind = "changed"
+++
No configuration changes are needed. Build errors for malformed `matchExpressions` entries and unmatched workload, `NetworkPolicy`, or `PodDisruptionBudget` selectors no longer start with `[K1895]`. Findings from the `architecture.distinctWorkloadSelectors` and `architecture.monitorSelectorMatchesService` scorecard rules no longer start with `[K1895]` either. All of these checks still enforce the same rules. `[K1895]` pointed to the Kix 0.10 changelog entry when `matchExpressions` checking was added.
