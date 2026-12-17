+++
kind = "note"
+++
No configuration changes are needed. When `networkPolicy.enable = true` and an instance calls a Service in another namespace, Kix now prefixes generated ingress policy names with the calling instance's namespace (for example, `apps-client-deployment-client-to-backend-ingress` instead of `client-deployment-client-to-backend-ingress`). On the first deploy after upgrading, Kix creates those policies under their new names. The old policies allow the same traffic and stay on the cluster until `kix deploy --prune` or `kix gc` removes them.
