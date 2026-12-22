+++
kind = "silent"
packages = ["experimental/n8n"]
+++
If a script creates workflows through n8n's internal REST API (`POST /rest/workflows`) and sets its own workflow ID, such as `my-workflow`, remove the `id` field from the request or set `env.N8N_WORKFLOWS_ALLOW_CUSTOM_IDS = "true"` on `n8n` (`packages.experimental.n8n`). Without that setting, n8n 3.7.4 answers with status 400 unless the ID has the format n8n generates (16 letters and digits). Existing workflows with other IDs keep running. Upstream plans to remove the setting in n8n 4.
