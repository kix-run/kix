+++
kind = "silent"
packages = ["experimental/n8n"]
touches-data = true
+++
If your n8n takes project roles from single sign-on (`env.N8N_SSO_SCOPES_PROVISION_PROJECT_ROLES = "true"`, or the same setting in the n8n editor), check that your identity provider sends the project roles claim for every user who needs a team project before you upgrade `n8n` (`packages.experimental.n8n`). The claim is `n8n_projects` for OIDC, unless you renamed it. For SAML it is the attribute mapped to project roles. When a user signs in without the claim, n8n 3.7.6 removes the user from all team projects, where n8n 3.7.4 left the user's projects as they were. Going back to 3.7.4 does not restore the removed access. To restore it, send the claim and have the user sign in again.
