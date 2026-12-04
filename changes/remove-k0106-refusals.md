+++
kind = "changed"
library = ["kix.options.oidc", "kix.options.mail"]
+++
Clusters and packages that already build on Kix 0.10 or later need no changes. If you are upgrading a custom package from Kix 0.9 or earlier, replace `kix.options.oidc` with `kix.contracts.oidc.options` and replace `kix.options.mail` with `kix.contracts.smtp.options`. Kix removed the `[K0106]` migration errors from Kix 0.10, so `kix.options.oidc` and `kix.options.mail` now fail with `attribute 'oidc' missing` and `attribute 'mail' missing`.
