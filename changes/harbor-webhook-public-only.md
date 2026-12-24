+++
kind = "silent"
packages = ["harbor"]
+++
`harbor` now sends webhook and Slack notifications to public addresses only. Core and jobservice set `HARBOR_WEBHOOK_EGRESS_POLICY` to `public_only`, so Harbor refuses a target on a private, loopback, link-local, or cloud metadata address, and a host name that resolves to one. Harbor 2.16.0 allows every address when the variable is unset. Nothing fails at deploy: a webhook to an internal receiver stops arriving, and jobservice logs "connections to private network address … are blocked"; saving a new one fails. To keep such a webhook, set `HARBOR_WEBHOOK_EGRESS_ALLOWLIST` to its host name or address, or set `HARBOR_WEBHOOK_EGRESS_POLICY` to `block_restricted` or `allow_all`, with the same value in both `core.env` and `jobservice.env`. The package header now also recommends `core.settings.project_creation_restriction = "adminonly"`, and says that any value in `core.settings` makes every Harbor setting read-only in the web page.
