+++
kind = "security"
packages = ["experimental/n8n"]
+++
`n8n` runs n8n 2.49.8 instead of 2.48.8, with a matching `n8nio/runners` sidecar. The new version fixes four advisories that upstream has assigned no CVE ids. GHSA-w6f8-8qh4-h3j4 (high): an expression could escape its sandbox and run code in the n8n process. GHSA-p3cc-p7wp-f2x7: WebSocket upgrade requests that nothing claimed held their connections open until the server ran out of file descriptors. GHSA-rqx8-m8xf-23ff: the editor received node errors without the redaction that execution data redaction applies. GHSA-g45f-rmpv-24vc: members could use the Chroma Vector Store node with the Chroma Cloud account of the host. The first deploy restarts the main pod and the workers once, and n8n adds 14 database migrations when it starts. In our test, n8n 2.48.8 started on a database that 2.49.8 had migrated and read its workflows, credentials, and executions.
