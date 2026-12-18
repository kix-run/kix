+++
kind = "added"
library = ["kix.contracts.oidc", "kix.contracts.smtp"]
+++
No configuration changes are needed. `kix.contracts.oidc.helpers.client`, `kix.contracts.smtp.helpers.server`, and `kix.contracts.smtp.helpers.settings` now take an optional `arg`, the name of the dependency a package takes the contract under. Their errors name that dependency. Without `arg`, they name `oidc` or `smtp` as before.
