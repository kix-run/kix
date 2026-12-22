+++
kind = "changed"
packages = ["experimental/keycloak"]
+++
Keycloak 26.8.4, which `keycloak` now deploys, changes some behaviour that needs no action. The Forgot password form sends at most one email to the same user every 30 seconds. A request during that time gets the same response and records a `SEND_RESET_PASSWORD_ERROR` event with the error `slow_down`. To change the time, set Cooldown between reset emails on the Send Reset Email step of the Reset Credentials flow, where `0` turns it off. When a client requires PKCE, the token endpoint now refuses an authorization code or a device code that was issued without a matching PKCE challenge. The logout endpoint now answers with an error for a disabled client. In the `http_server_requests_seconds` metric, requests that Keycloak rejects for an invalid path now have the `uri` label `/rejected-non-normalized-path` or `/rejected-invalid-path-character`.
