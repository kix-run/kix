# 2026-12-23 · `cli/kix-cli/src/commands/deploy/mod.rs` · `kix deploy --operator --offline --accept-migrations` accepts only what the cached build shows.

The list of accepted objects comes from the offline plan, which compares two
builds. When only the live object has the newer data version, or only the live
object needs a replace that deletes data, the list does not name it. The
operator then refuses, and its message suggests the flags the person already
passed. A deploy without `--offline` works.
