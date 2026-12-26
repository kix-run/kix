+++
kind = "added"
library = ["kix.contracts.oidc", "kix.contracts.smtp"]
+++
`kix.contracts.oidc.helpers.client`, `kix.contracts.smtp.helpers.server`, and `kix.contracts.smtp.helpers.settings` now take `arg`, the name the package takes the dependency under, such as `arg = "studioOidc";`. Their errors then name that dependency. Without `arg`, they name `oidc` or `smtp` as before.
