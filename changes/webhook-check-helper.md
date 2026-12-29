+++
kind = "added"
packages = ["experimental/aws-load-balancer-controller", "experimental/external-secrets", "experimental/mariadb-operator"]
library = ["kix.webhookCheck", "kix.options.webhookCheck"]
+++
`kix.webhookCheck` builds the Job that makes custom resources wait until an operator's admission webhooks answer. The first deploy after an upgrade runs the webhook-check Job of `aws-load-balancer-controller`, `external-secrets`, and `mariadb-operator` once more. `aws-load-balancer-controller` now uses `webhookCheck.image.pullPolicy`, which it ignored before.
