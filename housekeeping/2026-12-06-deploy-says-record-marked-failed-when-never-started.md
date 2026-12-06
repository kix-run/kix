# 2026-12-06 · `cli/kix-cli/src/commands/deploy/observer.rs` · A deploy that stops before it starts its record says the record "is marked Failed".

When creating a `PackageInstanceRevision` fails (for example, an admission policy denies it), `kix deploy` stops with "Nothing was applied to the cluster". The summary above it still says "Deployment record <name> is marked Failed" (`observer.rs:650`), but the record has no `status` at all. Seen on kind while testing an interrupted upgrade to revision format 3.
