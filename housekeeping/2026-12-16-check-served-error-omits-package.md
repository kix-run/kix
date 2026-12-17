# 2026-12-16 · `kix/lib/core/kind-decl.nix` · The unserved-version error from `checkServed` names the instance but not its package.

`checkServed` sets `instance = consumer` by hand on the library-wide `fail`, so the record has no `package` field. Other builder errors go through the scope's `fail`, which sets both. `mkCR` already passes the consumer scope's `fail` to `readinessFor`, and `checkServed` could take the same one.
