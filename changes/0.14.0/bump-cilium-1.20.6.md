+++
kind = "security"
packages = ["experimental/cilium"]
cve = ["CVE-2026-97044", "CVE-2026-97047", "CVE-2026-97048", "CVE-2026-97049", "CVE-2026-97053", "CVE-2026-85280"]
+++
`cilium` now installs Cilium 1.20.6 instead of 1.20.5. Cilium 1.20.6 builds with Go 1.26.12, `golang.org/x/net` 0.64.0, and `go-openapi/swag/yamlutils` 0.27.1, which fix these CVEs. Cilium does not say whether the CVEs affect it. The release also adds timeouts to the agent's HTTP servers for metrics and health checks, and fixes an agent crash on a policy with a malformed CIDR such as `10.0.0.0/08`. The first deploy after you upgrade restarts the Cilium agent and Envoy pods on every node once, and the Cilium operator once. The Envoy restart resets connections to pods that have an HTTP or other layer 7 policy. To go back to 1.20.5, deploy the previous Kix release. If RKE2 or another platform installs Cilium on your cluster, the platform chooses the Cilium version and this change does not affect it.
