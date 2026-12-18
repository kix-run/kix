+++
kind = "error"
library = ["cluster.capabilities.availabilityZones", "kix.availability.operandProblems"]
packages = ["experimental/rabbitmq-cluster", "experimental/clickhouse-keeper", "experimental/clickhouse-cluster", "experimental/stackgres-cluster", "experimental/alertmanager", "experimental/prometheus", "cnpg-cluster", "victoria-metrics-alert", "victoria-metrics-cluster"]
id = "K1040"
permanent = true
+++
At availability `zone`, if a Deployment or StatefulSet requests more replicas than the cluster's declared zones can hold, lower its replica count, set `replicasPerDomain = { count; reason; }` on the workload or `instances.<namespace>.<instance>.replicasPerDomain."<Kind>/<name>"` to allow multiple replicas per zone, or set the instance's `availability` to `"node"`. Kix now limits each zone in `cluster.capabilities.availabilityZones` to one replica by default (or `replicasPerDomain.count`) and stops the build with `[K1040]` when extra replicas would stay `Pending`. Previously, extra replicas built without an error and shared zones. The same check now covers operator-rendered pods: for example, a three-replica `rabbitmq-cluster` or `clickhouse-keeper` on a cluster that declares two zones now stops the build, where before one replica stayed `Pending` for good. Lower the replica count, declare more zones, or set the instance's `availability` to `"node"`.
