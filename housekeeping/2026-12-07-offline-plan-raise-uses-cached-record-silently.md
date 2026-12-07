# 2026-12-07 · `cli/kix-cli/src/commands/plan.rs` · An `--offline` plan works out the Kix version raise from the cached record and does not say so.

`document()` reads the last writer from the plan's baseline. Offline, that is the record this machine cached, not the cluster's deploy lock, so a deploy by another Kix since then is missed and the `Kix version:` warning (and `raises_kix`) can be missing or name the wrong version. The output does not mark the warning as coming from the cache.
