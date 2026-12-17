+++
kind = "changed"
cli = ["kix plan", "kix diff"]
+++
Existing clusters, packages, and saved plans need no changes. In JSON and YAML plans and `.kixplan` plan files, Kix now splits large field changes instead of replacing the whole value with `(N bytes, not shown)`. When an added, removed, or modified object or an added or removed list exceeds 16 KiB (such as a new section of a CustomResourceDefinition schema), Kix breaks it into smaller field or list-item changes of 16 KiB or less, up to about 4 MiB per plan.

Any value that remains over 16 KiB (such as a long string, or a change past the 4 MiB split limit) still reads `(N bytes, not shown)` and now carries its SHA-256 hash in `old_sha256` or `new_sha256` (`deployed_sha256` and `live_sha256` on `drift` and `earlier_deploys` entries). Kix hashes the redacted value in canonical JSON (RFC 8785), and omits hashes on Secrets. `kix deploy --plan` now compares large drifted live values by `live_sha256` so it catches post-review edits of the same byte length, and `kix plan` text output now prints large dry-run field changes in full like `kix diff`.
