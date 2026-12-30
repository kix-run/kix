+++
kind = "security"
packages = ["experimental/n8n"]
cve = ["CVE-2025-60876", "CVE-2026-38753", "CVE-2026-38755", "CVE-2026-124747"]
workaround = "Set `image.tag` to `3.7.7`, `image.digest` to `sha256:c4fbd417238ab9a44c29ef191a1ff09334db120ab5c3315db6983f274a6427c9`, and `runners.image.digest` to `sha256:ed06083936e777846b429940f9a4d4dbec0d403acac89f8089795c671f882848` on each instance of the package that runs n8n 3.7.6."
+++
`n8n` (`packages.experimental.n8n`) moves from n8n 3.7.6 to 3.7.7, and the task-runner sidecar moves with it. n8n's own notes list no security fix, but the new images contain patched libraries. The n8n image has a BusyBox that fixes four CVEs in its `wget`, `awk`, and shell. The task-runner image has a musl that fixes OVE-20261229-0001, and the n8n image still has the older musl without that fix. The `hono` library moves from 4.13.24 to 4.13.28, which fixes GHSA-fchq-xxfc-3c5m, GHSA-4g8q-x826-x59j, GHSA-wc4m-2pcm-27j4, GHSA-35wx-x9pq-979x, GHSA-w7f3-43qv-6mx9, GHSA-j3r2-rrfw-mq2r, GHSA-mw99-gmf7-9h45, and GHSA-c3fr-c59r-vjqg. n8n 3.7.7 adds no database migrations. In our test, n8n 3.7.6 started again on the database that 3.7.7 had used, so going back is deploying the previous package.
