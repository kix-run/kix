+++
kind = "added"
library = ["kix.contracts.oidc", "kix.contracts.smtp"]
+++
`kix.contracts.oidc.helpers.client`, `kix.contracts.smtp.helpers.server`, and `kix.contracts.smtp.helpers.settings` take an optional `arg`: the name the package takes the dependency under. It defaults to `"oidc"` or `"smtp"`. A package that takes the dependency under another name passes `arg = "<name>"`, and errors then name that dependency. Existing packages need no change.
