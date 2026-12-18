+++
kind = "added"
library = ["kix.contracts.oidc", "kix.contracts.smtp"]
+++
No configuration changes are needed. `kix.contracts.oidc.helpers.client`, `kix.contracts.smtp.helpers.server`, and `kix.contracts.smtp.helpers.settings` now accept an optional `arg` string (defaulting to `"oidc"` or `"smtp"`). Packages that take an OIDC or SMTP dependency under a custom name can pass `arg = "<name>"` so validation errors report that dependency name.
