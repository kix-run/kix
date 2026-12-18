+++
kind = "error"
packages = ["grafana", "harbor", "experimental/immich"]
library = ["kix.contracts.oidc"]
id = "K6136"
remove-in = "0.15"
+++
In your own packages, remove the `options` argument from calls to `kix.contracts.oidc.helpers.client`. A call that still passes it fails the build with `[K6136]`. The `oidc.enabled` and `oidc.realm` settings are now gone from `grafana`, `harbor`, `experimental/immich`, and every package that uses `kix.contracts.oidc.options`. Kix has refused them since 0.9.0, and setting either now fails as an unknown option. Two definitions that built before now fail: a cluster that sets `oidc.enabled` or `oidc.realm` to `null`, and a custom package that declares `kix.contracts.oidc.options` but never calls `helpers.client`. In both cases, remove the setting. Single sign-on is on whenever an `oidc` dependency is wired. For a multi-realm provider such as `keycloak`, set the realm in `config.realm` on `packages.experimental.oidc-client`.
