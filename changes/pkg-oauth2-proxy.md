+++
kind = "added"
packages = ["experimental/oauth2-proxy"]
+++
New package `packages.experimental.oauth2-proxy` puts a sign-in in front of an application that has none. It takes the application as `deps.upstream`, the provider as an `oidc` dependency (`kix.contracts.oidc`), and the visitors to admit as `emailDomains` and `allowedGroups`. The redirect address follows the instance's route, and the application receives the visitor's user ID, email address, and groups as headers.
