+++
kind = "error"
packages = ["grafana", "harbor", "experimental/immich"]
library = ["kix.contracts.oidc"]
id = "K6136"
remove-in = "0.15"
+++
In custom packages, remove the `options` argument from calls to `kix.contracts.oidc.helpers.client`. Passing `options` now fails the build with `[K6136]`. The `oidc.enabled` and `oidc.realm` settings of `grafana`, `harbor`, `experimental/immich`, and custom packages that use `kix.contracts.oidc.options` have been refused since Kix 0.9.0. They are now removed, so setting either fails as an unknown option. Two cases fail that did not fail before: a cluster that set `oidc.enabled` or `oidc.realm` to `null`, and a custom package that declares `kix.contracts.oidc.options` without calling `helpers.client`, which ignored both settings. In both cases, remove the setting. Single sign-on is enabled whenever an `oidc` dependency is wired, and multi-realm providers such as `keycloak` take the realm in `config.realm` on `packages.experimental.oidc-client`.
