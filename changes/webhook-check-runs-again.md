+++
kind = "note"
packages = ["experimental/aws-load-balancer-controller", "experimental/external-secrets", "experimental/mariadb-operator"]
+++
The first deploy after an upgrade runs the webhook-check Job of `aws-load-balancer-controller`, `external-secrets`, and `mariadb-operator` once more. `aws-load-balancer-controller` now uses `webhookCheck.image.pullPolicy`, which it ignored before. If you change these Jobs with `partsOverlays`, the part `webhookCheckRbac` is now `webhookCheckRole`, and `webhookCheckMount` is gone.
