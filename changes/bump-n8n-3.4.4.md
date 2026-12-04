+++
kind = "silent"
packages = ["experimental/n8n"]
touches-data = true
+++
`n8n` runs n8n 3.4.4 instead of 2.49.9, with a matching `n8nio/runners` sidecar. This is n8n's first stable 3.x release, and upstream says the move from 2.x is one way. Before you upgrade, open **Settings > Migration Report** on the 2.x instance and fix what it lists: n8n 3.0 removes some nodes and node versions, the Code node's `$evaluateExpression()`, and the Local File and URL sources of Execute Sub-workflow, and a Slack Trigger now needs a signing secret on its credential. Then back up the n8n database and keep the `encryptionKey` secret with it. When n8n 3.4.4 first starts, it migrates the database and turns on encryption key rotation. Upstream's n8n Helm chart says that to go back to n8n 2.x, "you restore this backup". To go back, restore the backup into the database while no n8n pod runs, then deploy the previous Kix release. n8n lists every change on its v3.0 breaking changes page (https://docs.n8n.io/changelog/v30-breaking-changes).
