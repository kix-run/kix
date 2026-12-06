# 2026-11-18 · `cli/kix/src/cluster/readiness/mod.rs` · A deploy stops at 300 s even when `--timeout 20m` allows more.

On `clusters/test-openbao.nix`, the ExternalSecret waits for a value that a person writes by hand (the header's seed command). With `kix deploy openbao --timeout 20m`, the deploy failed at "hard ceiling 300s exceeded" after 5 minutes, so the header's "while the deploy waits" step does not work as written. Seen on kind (`bump-slot-2`) during the OpenBao 2.7.2 bump.

Confirmed on kind, 2026-12-05: `kix deploy openbao --timeout 20m` on `test-openbao`, without the seed, stopped with "ExternalSecret/app-credentials ... hard ceiling 300s exceeded". `HARD_CEILING` in `cli/kix/src/cluster/readiness/mod.rs` is still a fixed five minutes that `--timeout` does not raise. The entry `2026-10-02-package-cannot-declare-first-start-readiness-budget.md` has the same cause.
