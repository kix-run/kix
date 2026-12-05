+++
kind = "fixed"
packages = ["experimental/falco"]
+++
`falco` alerts now name the container and pod they come from. The package's `falco.yaml` left out Falco's default `append_output: [ { suggested_output: true } ]`, so the default rules' alerts carried no `container_id`, `container_name`, `k8s_pod_name`, or `k8s_ns_name`. Each Falco pod restarts once on the upgrade.
