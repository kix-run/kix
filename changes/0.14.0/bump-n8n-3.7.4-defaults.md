+++
kind = "changed"
packages = ["experimental/n8n"]
+++
In n8n 3.7.4, which `n8n` (`packages.experimental.n8n`) now deploys, the `execution-ledger` and `execution-limits` modules are on by default, so n8n counts workflow runs in its database. It enforces limits only with an n8n license that includes them. To turn both modules off, set `env.N8N_DISABLED_MODULES = "execution-ledger,execution-limits"`. Scheduled tasks of AI agents now run on n8n's database-backed scheduler instead of timers in the main process. To keep the timers, set `env.N8N_SCHEDULER_AGENT_TASKS_ENABLED = "false"`.
