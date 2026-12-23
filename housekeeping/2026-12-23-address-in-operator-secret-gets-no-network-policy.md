# 2026-12-23 · `kix/lib/eval/edges.nix` · A pod that reads an address from a Secret Kix does not build gets no network policy, and no warning.

A package read a database URL from CloudNativePG's `<cluster>-app` Secret (key
`uri`) through `scope.mkSecretRef`. Kix wrote no rule to admit the pod to the
database, and the build said nothing. Under default deny the connection would
have been blocked. The Secret's `requires` names the database cluster, so the
build does know the pod depends on it. `analyzeEdges` warns only when a workload
references a Service itself. `kix.facts.connect` is the way to state it by hand.
