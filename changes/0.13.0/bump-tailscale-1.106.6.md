+++
kind = "security"
packages = ["experimental/tailscale"]
cve = ["CVE-2026-107494", "CVE-2026-121482", "CVE-2026-84786", "CVE-2026-88823", "CVE-2026-107493", "CVE-2026-140044", "CVE-2026-84785", "CVE-2026-88822"]
+++
`tailscale` now runs the Tailscale Kubernetes operator 1.106.6 instead of 1.106.4, with the 1.106.6 proxy, k8s-proxy, nameserver, and recorder images. These images are built on Alpine 3.24 and upgrade their Alpine packages at build time, which fixes the OpenSSL and BusyBox vulnerabilities that the 1.106.4 images carried. The proxies also stop reporting a MagicSock error on IPv4-only networks, and a Connector proxy no longer routes traffic without the Tailnet Lock signing checks. The operator, its CRDs, and its RBAC rules are the same as in 1.106.4. The first deploy after you upgrade restarts the operator, and the operator then restarts each proxy pod once to move it to the new image.
