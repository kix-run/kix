+++
kind = "silent"
packages = ["experimental/n8n"]
+++
n8n 3.7.6, which `n8n` (`packages.experimental.n8n`) now deploys, refuses four things that 3.7.4 allowed. With `env.N8N_COMMUNITY_PACKAGES_ENABLED = "false"`, n8n no longer loads installed community packages, so workflows that use their nodes fail. Remove that setting if you need those nodes. A person who calls a workflow through a custom MCP server needs permission to execute workflows in the server's project. A source control pull that moves a workflow, a credential, or a data table to another project needs the permissions to move and create it (for a data table, to update and create it and to read its rows), and an API key that pulls needs the same scopes. Testing or connecting a credential fails when it uses a secret from an external secrets provider that is not shared with the credential's project, so share the provider with that project.
