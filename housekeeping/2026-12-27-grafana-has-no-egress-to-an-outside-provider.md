# 2026-12-27 · `kix/packages/stable/grafana` · Grafana declares no egress to an OpenID Connect provider outside the cluster.

With an `oidc` import, Grafana calls the provider's token and userinfo URLs. The
package builds a network policy for the mail server only, so under default deny
the sign-in probably fails. Read in the code, not tested.
`kix.contracts.oidc.helpers.egressPolicy` opens the port of the issuer, and
Grafana needs the ports of `endpoints.tokenUrl` and `endpoints.userinfoUrl`,
which can be inside the cluster.
