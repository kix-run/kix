+++
kind = "error"
id = "K9719"
library = ["scorecard.levels", "scorecard.exceptions"]
remove-in = "0.14"
removed = true
+++
Remove `library.helmConnectionsUnverified` from `scorecard.levels` and `scorecard.exceptions`. Referencing it now fails the build with `[K9719]`. Kix removed this warning because it offered no actionable fix and generated network policies already allow traffic to every `Service` a Helm chart workload references. Kix also ignores `meta.isHelm`; custom packages that still set it continue to build and can remove the key.
