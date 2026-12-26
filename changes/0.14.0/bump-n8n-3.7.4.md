+++
kind = "security"
packages = ["experimental/n8n"]
cve = ["CVE-2026-143884", "CVE-2026-143936", "CVE-2026-143937", "CVE-2026-143938", "CVE-2026-143940", "CVE-2026-143941", "CVE-2026-143942", "CVE-2026-143943", "CVE-2026-143946", "CVE-2026-143947", "CVE-2026-143948", "CVE-2026-143949", "CVE-2026-144275", "CVE-2026-144276", "CVE-2026-144277", "CVE-2026-144283", "CVE-2026-123873"]
+++
`n8n` (`packages.experimental.n8n`) moves from n8n 3.6.6 to 3.7.4, and the task-runner sidecar moves with it. Both images move from Node.js 26.14.0 to 26.15.1, which includes the fixes of the Node.js 26.15.0 security release. n8n 3.7.4 adds 11 database migrations, which run when the first pod starts. Back up the database before you upgrade. In our test, n8n 3.6.6 started on a database that 3.7.4 had migrated, ran its workflows, resumed waiting executions, and decrypted credentials that 3.7.4 had written, so going back was deploying the previous package. An instance that turned on the `execution-limits` module in 3.6.6 needs the backup to go back.
