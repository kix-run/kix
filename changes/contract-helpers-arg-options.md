+++
kind = "error"
packages = ["grafana", "harbor", "experimental/immich"]
library = ["kix.contracts.oidc"]
id = "K6136"
remove-in = "0.15"
+++
In custom packages, remove the `options` argument from calls to `kix.contracts.oidc.helpers.client`. Passing `options` now fails the build with `[K6136]`. In cluster definitions, remove any remaining `oidc.enabled` or `oidc.realm` settings from `grafana`, `harbor`, `experimental/immich`, or custom packages that use `kix.contracts.oidc.options`. `kix.contracts.oidc.options` no longer defines those removed options, so setting either now fails as an unknown option. Single sign-on is enabled whenever an `oidc` dependency is wired, and multi-realm providers such as `keycloak` take the realm in `config.realm` on `packages.experimental.oidc-client`. Clusters that use only built-in packages and do not set `oidc.enabled` or `oidc.realm` need no changes.
