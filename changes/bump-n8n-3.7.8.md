+++
kind = "security"
packages = ["experimental/n8n"]
cve = ["CVE-2026-16052", "CVE-2026-115791", "CVE-2026-124249", "CVE-2026-116566", "CVE-2026-115559", "CVE-2026-113351", "CVE-2026-115506", "CVE-2026-117610", "CVE-2026-118370", "CVE-2026-124317", "CVE-2026-134703"]
workaround = "Set `image.tag` to `3.7.8`, `image.digest` to `sha256:17c429f174cac6406a9a6167323bbe1e27716df09cab6e170cfba20384d2ebce`, and `runners.image.digest` to `sha256:8e7d426c1de67674d91c4c27edd6e033c5f7fa4ad94ee654ef69c83654084093` on each instance of the package that runs n8n 3.7.7. The breaking change of Python 3.15 then applies too."
+++
`n8n` (`packages.experimental.n8n`) moves from n8n 3.7.7 to 3.7.8, and the task-runner sidecar moves with it. n8n's own notes list no security fix, but the task-runner image moves from Python 3.13.18 to 3.15.3, which fixes CVEs in the standard library and in the XML parser expat. Python Code nodes can import the affected modules only when you allow them in `/etc/n8n-task-runners.json`, whose default allows no imports. n8n 3.7.8 adds no database migrations. In our test, n8n 3.7.7 started again on the database that 3.7.8 had used, so going back is deploying the previous package.
