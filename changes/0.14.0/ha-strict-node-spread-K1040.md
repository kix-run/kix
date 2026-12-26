+++
kind = "error"
library = ["cluster.capabilities.availabilityZones", "kix.availability.operandProblems"]
packages = ["experimental/rabbitmq-cluster", "experimental/clickhouse-keeper", "experimental/clickhouse-cluster", "experimental/stackgres-cluster", "experimental/alertmanager", "experimental/prometheus", "cnpg-cluster", "victoria-metrics-alert", "victoria-metrics-cluster"]
id = "K1040"
permanent = true
+++
At availability `zone`, if a workload requests more replicas than `cluster.capabilities.availabilityZones` can hold, lower its replica count, declare all of the cluster's zones, set `instances.<namespace>.<instance>.availability = "node";`, or (for built-in Deployments and StatefulSets that scale with load) set `instances.<namespace>.<instance>.replicasPerDomain."<Kind>/<name>" = { count; reason; }` or pass `replicasPerDomain` to the workload builder. Kix now caps each declared zone at 1 replica by default (or `replicasPerDomain.count`) and fails the build with `[K1040]` when extra replicas would remain `Pending`. Previously, built-in workloads shared zones without an error, while operator-managed workloads such as a three-replica `rabbitmq-cluster` or `clickhouse-keeper` on a two-zone cluster left extra pods permanently `Pending`.
