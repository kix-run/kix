+++
kind = "changed"
packages = ["experimental/keycloak"]
+++
Keycloak 26.8.3, which `keycloak` now deploys, changes some behaviour without refusing anything. A login that skips the steps for the level of authentication the client requested now fails instead of completing at a lower level. The `jboss-logging` event listener writes a backslash in a value as `\\`, so log parsers that match the exact text need updating. With Trust Email on, an OpenID Connect identity provider's `email_verified=false` in the ID token now applies when the UserInfo response omits the claim. A brokered SAML assertion with a OneTimeUse condition is accepted only once and for at most an hour by default. With the `par` feature off, OpenID Connect discovery no longer lists the pushed authorization request endpoint.
