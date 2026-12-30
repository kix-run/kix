# 2026-12-30 · `kix/packages/experimental/betterdb` · BetterDB logs an error every 30 seconds when its Valkey uses Sentinel.

In `clusters/test-betterdb.nix`, the BetterDB in `betterdb-sentinel` logs
`Failed to capture initial state for Default` and `NOPERM User default has no
permissions to run the 'acl|users' command`. The default connection goes to
the Sentinel port, where the user may not run `ACL USERS`. The connections to
the data nodes work. The errors hide others in the log. Seen with BetterDB
0.63.0. Look at `config-monitor.service.ts` upstream, and at the Sentinel
ACL in `kix/packages/stable/valkey/default.nix`.
