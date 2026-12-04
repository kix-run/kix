+++
kind = "changed"
library = ["kix.contracts.redis", "kix.contracts.smtp", "kix.contracts.oidc", "kix.contracts.gateway"]
+++
Clusters and packages that already build on Kix 0.10 or later need no changes. If you are upgrading a custom package from Kix 0.9 or earlier, read contract helpers under `helpers` (such as `kix.contracts.redis.helpers.usesSentinel`): `claims` on `kix.contracts.gateway`, `client` and `endpointKeys` on `kix.contracts.oidc`, `usesSentinel` and `requirePlaintext` on `kix.contracts.redis`, and `server`, `settings`, and `egressPolicy` on `kix.contracts.smtp`. Replace `credentialKeys` on the `oidc`, `redis`, and `smtp` contracts with `fields.credentials.keys`, and replace `kix.contracts.oidc.clientOptions` with `kix.contracts.oidc.options`. Kix removed the `[K6218]` migration errors from Kix 0.10, so those old attribute names now fail with `attribute '<name>' missing`.
