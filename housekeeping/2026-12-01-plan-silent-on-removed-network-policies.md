# 2026-12-01 · `kix plan` · A NetworkPolicy removed from the build keeps enforcing until `kix deploy --prune`, and the plan does not say so.

A field report (Kix 0.10.0): after a `kube-system` default-deny left the build, it kept blocking traffic until a prune. Nothing in the plan says that a removed policy still changes traffic until it is pruned. Related: `2026-11-26-prune-deletes-policies-before-operator-made-pods.md`.
