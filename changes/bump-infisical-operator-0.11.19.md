+++
kind = "security"
packages = ["experimental/infisical-operator"]
cve = ["CVE-2026-84445", "CVE-2026-84304", "CVE-2026-84303", "CVE-2026-41178", "CVE-2026-128086"]
+++
`infisical-operator` now runs Infisical operator 0.11.19 instead of 0.11.18. The release updates gRPC-Go to 1.83.2 and OpenTelemetry-Go to 1.47.0, which fix CVE-2026-84445, CVE-2026-84304, CVE-2026-84303, CVE-2026-41178, CVE-2026-128086, and GHSA-hrxh-6v49-42gf, which has no CVE id. The CRDs and RBAC rules do not change, and the operator reads the objects 0.11.18 wrote. The first deploy after you upgrade replaces the operator pod once. The release also adds an opt-in `--namespace-isolation` flag, which you can pass with `extraArgs`. With it on, the operator refuses a v1beta1 resource that references an object in another namespace, so an InfisicalAuth outside the operator's namespace then needs its own InfisicalConnection.
