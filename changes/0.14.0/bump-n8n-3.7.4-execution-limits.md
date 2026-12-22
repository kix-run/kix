+++
kind = "silent"
packages = ["experimental/n8n"]
touches-data = true
+++
If you turned on the `execution-limits` module in `n8n` (`packages.experimental.n8n`) through `env.N8N_ENABLED_MODULES`, back up the n8n database before you upgrade. When n8n 3.7.4 first starts, it moves the instance limit to another table. It deletes the `defaultProjectMaxExecutions` setting and the audit rows of earlier limit changes, and when several policies are assigned to one scope, it keeps only one assignment. n8n 3.6.6 does not find the moved limit and cannot write audit rows to the migrated database. To go back, stop both n8n Deployments, restore the backup, and deploy the previous package.
