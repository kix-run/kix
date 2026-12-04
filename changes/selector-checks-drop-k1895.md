+++
kind = "changed"
+++
Failures from validation checks 9, 12, 14, and 25 and findings from the scorecard rules `architecture.distinctWorkloadSelectors` and `architecture.monitorSelectorMatchesService` no longer start with `[K1895]`. That change id marked the Kix 0.10 release, when these checks started to read `matchExpressions`. The checks themselves have not changed.
