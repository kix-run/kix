+++
kind = "added"
packages = ["experimental/oauth2-proxy"]
+++
New package `packages.experimental.oauth2-proxy` puts a sign-in in front of an application that has none. It takes the application as `deps.upstream`, the provider as an `oidc` dependency (`kix.contracts.oidc`), and the visitors to admit as `emailDomains`, `allowedGroups`, or both. A sign-in lasts 12 hours, and `cookieRefresh` asks the provider at an interval whether the visitor may still enter. The build stops when the application's instance has an address of its own, such as an Ingress, unless `acceptedRoutes` names it. The redirect address follows the instance's route, and the application receives the visitor's user ID, email address, and groups as headers.
