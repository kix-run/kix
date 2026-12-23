# The broker settings that Strimzi 1.4.0 writes itself (FORBIDDEN_PREFIXES and
# FORBIDDEN_PREFIX_EXCEPTIONS in
# api/src/main/java/io/strimzi/api/kafka/model/kafka/KafkaClusterSpec.java
# upstream). The operator drops one from the Kafka resource and only logs it, so
# kafka-cluster refuses it in `brokerConfig`.
{
  prefixes = [
    "listeners"
    "advertised."
    "broker."
    "listener."
    "host.name"
    "port"
    "inter.broker.listener.name"
    "sasl."
    "ssl."
    "security."
    "password."
    "log.dir"
    "zookeeper."
    "authorizer."
    "super.user"
    "cruise.control.metrics.topic"
    "cruise.control.metrics.reporter.bootstrap.servers"
    "node.id"
    "process.roles"
    "controller."
    "metadata.log.dir"
    "client.quota.callback.static.kafka.admin."
    "client.quota.callback.static.produce"
    "client.quota.callback.static.fetch"
    "client.quota.callback.static.storage.per.volume.limit.min.available."
    "client.quota.callback.static.excluded.principal.name.list"
    "prometheus.metrics.reporter."
    "cordoned.log.dirs"
    "delegation.token."
  ];

  allowed = [
    "sasl.server.max.receive.size"
    "ssl.cipher.suites"
    "ssl.protocol"
    "ssl.enabled.protocols"
    "ssl.secure.random.implementation"
    "cruise.control.metrics.topic.num.partitions"
    "cruise.control.metrics.topic.replication.factor"
    "cruise.control.metrics.topic.retention.ms"
    "cruise.control.metrics.topic.auto.create.retries"
    "cruise.control.metrics.topic.auto.create.timeout.ms"
    "cruise.control.metrics.topic.min.insync.replicas"
    "broker.session.timeout.ms"
    "broker.heartbeat.interval.ms"
    "controller.socket.timeout.ms"
    "controller.quorum.election.backoff.max.ms"
    "controller.quorum.election.timeout.ms"
    "controller.quorum.fetch.timeout.ms"
  ];
}
