+++
kind = "changed"
library = ["kix.options.oidc", "kix.options.mail"]
+++
Packages that already build on Kix 0.10 or later need no changes. Kix removed the `[K0106]` migration errors for the option sets that moved to contracts in Kix 0.10. `kix.options.oidc` and `kix.options.mail` now fail with `attribute 'oidc' missing` and `attribute 'mail' missing`. Use `kix.contracts.oidc.options` and `kix.contracts.smtp.options` instead.
