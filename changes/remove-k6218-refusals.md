+++
kind = "changed"
library = ["kix.contracts.redis", "kix.contracts.smtp", "kix.contracts.oidc", "kix.contracts.gateway"]
+++
Packages that already build on Kix 0.10 or later need no changes. Kix removed the `[K6218]` migration errors for the names contracts gave their functions before Kix 0.10. An old name such as `kix.contracts.redis.usesSentinel` now fails with `attribute 'usesSentinel' missing`. Use the name under `helpers` instead, such as `kix.contracts.redis.helpers.usesSentinel`. Use `fields.credentials.keys` instead of `credentialKeys`, and `kix.contracts.oidc.options` instead of `kix.contracts.oidc.clientOptions`.
