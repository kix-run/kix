+++
kind = "security"
packages = ["harbor"]
workaround = "allow only Prometheus to reach port 8001 of the registry pods, or set `metrics.enabled = false` on the `harbor` instance and allow no pod to reach that port."
+++
On port 8001, the `harbor` registry pod now serves only `/metrics`, and only when metrics are on. The registry's own metrics listener answers inside the pod only, and one more container, `metrics`, an nginx from `portal.image`, passes on `/metrics`. `registryMetrics.resources` sets that container's requests and limits. The registry's Service, ServiceMonitor, and alerts stay the same. On the first deploy after the upgrade, the registry pods restart once. With one registry pod on a storage claim, pushes and pulls stop until the new pod is ready.
