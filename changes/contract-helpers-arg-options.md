+++
kind = "error"
packages = ["grafana", "harbor", "experimental/immich"]
library = ["kix.contracts.oidc"]
id = "K6136"
remove-in = "0.15"
+++
Remove `options` from calls to `kix.contracts.oidc.helpers.client`. The helper now fails with `[K6136]` when it receives `options`. The `oidc` option set from `kix.contracts.oidc.options` no longer recognises `oidc.enabled` or `oidc.realm`, so a cluster that still sets either fails as an unknown option. Single sign-on is on whenever the instance has an `oidc` dependency, and the realm is set on that dependency.
