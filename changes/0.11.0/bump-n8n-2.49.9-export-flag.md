+++
kind = "changed"
packages = ["experimental/n8n"]
+++
n8n 2.49 renames the `includeArchivedWorkflows` field of its beta package export endpoint (`POST /api/v1/n8n-packages/export`) to `includeArchived`, and the CLI flag to `--include-archived`. A request that still sends the old field gets a 400 response, so update any script that calls the endpoint with it.
