+++
kind = "silent"
packages = ["experimental/n8n"]
touches-data = true
+++
Before upgrading `n8n` (`packages.experimental.n8n`), open Settings > Migration Report on your 2.x instance and fix everything it reports, then back up the n8n database and keep the `encryptionKey` secret with that backup. `n8n` now runs n8n 3.4.4 instead of 2.49.9, with a matching `n8nio/runners` sidecar (n8n 3.x has been stable since 3.4.1). n8n 3.0 removes several nodes and node versions, `$evaluateExpression()` in the Code node, and the Local File and URL sources in Execute Sub-workflow. Slack Trigger nodes also require a signing secret on their credential now. When n8n 3.4.4 first starts, it migrates the database and turns on encryption key rotation. Upstream treats upgrading from 2.x as one-way, and its n8n Helm chart notes that returning to 2.x requires restoring that backup. To go back, stop both n8n Deployments so no n8n pod is running, restore the backup into the database, and deploy the previous Kix version. For the full list of changes, see n8n's v3.0 breaking changes page (https://docs.n8n.io/changelog/v30-breaking-changes).
