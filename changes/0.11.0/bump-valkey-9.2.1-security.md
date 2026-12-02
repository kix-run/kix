+++
kind = "security"
packages = ["valkey"]
cve = ["CVE-2026-130822"]
+++
`valkey` now runs Valkey 9.2.1, which fixes CVE-2026-130822, a use-after-free crash in client eviction when `maxmemory-clients` is set. Valkey 9.1.3 has the bug. If you cannot upgrade yet, leave `maxmemory-clients` unset, which is the default.
