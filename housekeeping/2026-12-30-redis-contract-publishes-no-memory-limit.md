# 2026-12-30 · `kix/contracts/stable/redis.nix` · BetterDB does not know the memory limit of the Valkey it monitors, though Kix does.

The `valkey` package sets `resources.limits.memory`, but `kix.contracts.redis`
has no field for it. BetterDB 0.63.0 then compares fork memory with the RAM of
the node and advises setting a limit, so a user copies the number into
`env.DB_MEMORY_LIMIT_BYTES` of `betterdb` by hand. The two values drift apart
when someone changes the Valkey's limit. Look at `owned` in
`kix/packages/experimental/betterdb/default.nix`.
