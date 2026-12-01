# 2026-12-01 · `docs/` · No how-to explains network policy for operator-created pods; authors learn `kix.operandPolicy` from package source.

A field report (Kix 0.10.0) needed policies for many operator-made pods (GPU operator operands, training jobs, agent Jobs) and copied the pattern from the alertmanager package. The docs have no page with the usual DNS, API server and egress rules for operands. Related: `2026-10-02-operandpolicy-callers-repeat-intent-translation.md`.
