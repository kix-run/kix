+++
kind = "note"
packages = ["experimental/n8n"]
+++
`n8n` runs n8n 2.49.8 instead of 2.41.5, with a matching `n8nio/runners` sidecar. The first deploy restarts the main pod and the workers once, and n8n migrates the database when it starts. Workflows, credentials, and past executions carry over. Upstream documents no way back to an older version. In our tests, n8n 2.48.8 started on a database that 2.49.8 had migrated, n8n 2.48.6 on one that 2.48.8 had migrated, and n8n 2.41.5 on one from 2.48.6, and each read the workflows and credentials. We did not start 2.41.5 on a database from 2.49.8, so back up the database before you upgrade, and to go back, deploy the previous Kix release and restore the backup if n8n fails to start. Clusters must run Kubernetes 1.25 or later (see `[K1269]`).
