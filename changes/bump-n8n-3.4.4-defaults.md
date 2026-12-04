+++
kind = "changed"
packages = ["experimental/n8n"]
+++
`n8n` 3.4.4 changes several defaults. A Code node task times out after 60 seconds instead of 300. To keep 300, set `env.N8N_RUNNERS_TASK_TIMEOUT = "300"`, which the package also passes to the task-runner sidecar. n8n now enforces its Content-Security-Policy, so a script that a proxy injects into the editor no longer runs. Chat Hub is off unless `N8N_ENABLED_MODULES` lists `chat-hub`. Unverified community packages no longer install or load unless `N8N_UNVERIFIED_PACKAGES_ENABLED` is `"true"`. The Compression node stops at 256 MiB of decompressed data and 1,000 archive entries. The n8n image no longer includes GraphicsMagick. The package no longer sets `OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS`, because n8n 3 always runs manual executions on the workers in queue mode, and it now sets `N8N_RUNNERS_MODE = "external"` on the main instance as well.
