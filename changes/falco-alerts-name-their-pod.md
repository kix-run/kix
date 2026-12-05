+++
kind = "fixed"
packages = ["experimental/falco"]
+++
Alerts from `falco` (`packages.experimental.falco`) now include container, pod, and namespace fields (`container_id`, `container_name`, `k8s_pod_name`, and `k8s_ns_name`) by default. Previously, the package omitted `append_output: [ { suggested_output: true } ]` from `falco.yaml`, so alerts from Falco's default rules left out those fields. Unless your instance sets `settings.append_output`, the first deploy after upgrading updates Falco's ConfigMap and restarts each Falco pod once.
