+++
kind = "fixed"
+++
`[K9285]` `ResourceQuota` errors and `kix.usage` quantity errors no longer begin with `kix:` and now print their remediation on a `Fix:` line. In `kix check -o json`, `[K9285]` errors now set `id` to `"K9285"` and `fix` to the remediation instead of embedding both in `message`.
