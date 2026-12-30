+++
kind = "error"
packages = ["grafana", "harbor", "experimental/immich"]
library = ["kix.contracts.oidc"]
id = "K6136"
remove-in = "0.16"
removed = true
+++
`kix.contracts.oidc.helpers.client` no longer takes `options`, and a call that passes it fails with `[K6136]`. Remove the `options` argument, usually `options = config.oidc;`, from the call in your packages.

The settings `oidc.enabled` and `oidc.realm` no longer exist on `grafana`, `harbor`, `experimental/immich`, or any package that declares `kix.contracts.oidc.options`. Since 0.9.0, `helpers.client` has refused them unless they were `null`. A cluster that sets either one to `null`, or sets either one on a package that never calls `helpers.client`, now fails with an unknown-option error. Remove the setting. To choose a Keycloak realm, set `config.realm` on the `packages.experimental.oidc-client` instance.
