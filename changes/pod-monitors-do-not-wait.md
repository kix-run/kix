+++
kind = "fixed"
packages = ["cnpg-cluster", "experimental/ceph-cluster", "experimental/clickhouse-cluster", "experimental/clickhouse-keeper", "experimental/cnpg-pooler", "experimental/envoy-gateway", "experimental/kafka-cluster", "experimental/rabbitmq-cluster", "experimental/stackgres-cluster"]
+++
Alerts that a database, message broker, or gateway is down no longer fire while its first metrics are only waiting for a deploy. Kix applied the PodMonitor of these packages after their pods were ready, but the alert rules at once. A slow or failed deploy therefore left the rules without metrics, and the alert fired although the pods were running. Kix now applies the PodMonitor without waiting for the pods.
