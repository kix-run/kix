+++
kind = "security"
packages = ["experimental/external-secrets"]
cve = ["CVE-2026-97054", "GHSA-p676-6hwh-f7r5"]
+++
`external-secrets` now runs External Secrets Operator v3.0.0 (was v2.15.0). In v2.15.0, anyone who could create a SecretStore and its Secret could make the controller sign in to a Kubernetes API server as the controller's own ServiceAccount, through a kubeconfig in `authRef` that named a local file or a program to run. v3.0.0 refuses such a kubeconfig (GHSA-p676-6hwh-f7r5). Upstream also builds v3.0.0 with Go 1.27.5, which contains the fix for CVE-2026-97054 in Go's standard library. Read the entry about upgrading to External Secrets Operator v3.0.0 under the breaking changes before you deploy. The first deploy restarts the controller, the webhook, and the cert-controller once. Existing ExternalSecrets, stores, and the Secrets they wrote stay in place.
