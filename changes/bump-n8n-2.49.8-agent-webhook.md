+++
kind = "changed"
packages = ["experimental/n8n"]
+++
n8n 2.49 lets external apps send messages to agents through a webhook channel, under the path `agent-webhook` (`N8N_ENDPOINT_AGENT_WEBHOOK`). Only the main instance serves it. n8n builds its public address from the editor URL that `n8n` already sets, so the route needs no change. To point it at another address, set `env.N8N_AGENT_WEBHOOK_URL`.
