+++
kind = "changed"
packages = ["experimental/n8n"]
+++
When an OAuth client of n8n, such as an MCP client, sends a refresh token that it already exchanged more than 30 seconds ago, n8n 3.7.6 ends that sign-in, deletes all access tokens the user has for that client, and the client must authorize again. n8n 3.7.4 only refused the request. Within the 30 seconds, n8n now accepts the old token, so parallel refresh requests work. On `n8n` (`packages.experimental.n8n`), set the number of seconds with `env.N8N_OAUTH_SERVER_REFRESH_TOKEN_REUSE_GRACE_SECONDS`. To only refuse the request after that time, set `env.N8N_OAUTH_SERVER_REFRESH_TOKEN_REUSE_REVOCATION_ENABLED = "false"`. n8n 3.7.6 keeps exchanged refresh tokens in the database, and 3.7.4 accepts them again until they expire, 30 days after n8n issued them. If you go back to 3.7.4, first revoke the access of the connected OAuth clients in n8n under Settings > Instance-level MCP, and then connect the clients again.
