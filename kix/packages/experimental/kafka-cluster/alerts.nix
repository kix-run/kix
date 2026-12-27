# PrometheusRule alerts for the kafka-cluster package. The series come from the
# Kafka nodes, the topic and user operators, and the extra metrics Deployment,
# through one PodMonitor each. A PodMonitor's series carry
# `job="<namespace>/<PodMonitor>"`.
{
  config,
  scope,
  lib,
  kix,
  prometheus ? null,
  ...
}@args:
let
  name = scope.instanceName;
  ns = scope.namespaceName;
  cluster = "Kafka cluster ${ns}/${name}";
  status = "kubectl get kafka ${name} -n ${ns} -o yaml";

  selectorOf = part: ''namespace="${ns}",job="${ns}/${name}-${part}"'';
  sel = selectorOf "kafka";
  podsOf = pool: ''pod=~"${name}-${name}-${pool}-[0-9]+"'';
  brokers = "${sel},${podsOf "broker"}";
  controllers = "${sel},${podsOf "controller"}";
  entityOperator = selectorOf "entity-operator";
  extraMetrics = selectorOf "extra-metrics";

  # From the kubelet's metrics. The general rule for full volumes warns at 3% of
  # free space, and a Kafka node that runs out of space stops.
  volumes = ''namespace="${ns}",persistentvolumeclaim=~"data-0-${name}-${name}-(broker|controller)-[0-9]+"'';
  freeSpace = "max by (namespace, persistentvolumeclaim) (kubelet_volume_stats_available_bytes{${volumes}}) / max by (namespace, persistentvolumeclaim) (kubelet_volume_stats_capacity_bytes{${volumes}})";
  volumeFix = "Shorten the retention of the largest topics, or raise brokers.storage.size or controllers.storage.size.";

  nodes = config.controllers.replicas + config.brokers.replicas;
  noAnswer =
    selector:
    kix.targetDownExpr {
      by = [
        "namespace"
        "job"
      ];
      inherit selector;
    };
  total = metric: "sum by (namespace, job) (${metric}{${sel}}) > 0";
  activeControllers = "kafka_controller_kafkacontroller_activecontrollercount{${controllers}}";
  lag = config.metrics.maxConsumerLag;
in
kix.alerts {
  alerts = {
    KafkaDown = {
      expr = noAnswer brokers;
      "for" = "5m";
      severity = "critical";
      summary = "No broker of a Kafka cluster answers.";
      description = "No broker of the ${cluster} has answered a scrape for 5 minutes, so applications probably cannot connect. Check the pods ${name}-${name}-broker-* in namespace ${ns}, and ${status}.";
    };
    KafkaNodeDown = {
      # A pod that never started has no series, so this counts the nodes.
      expr = "sum by (namespace, job) (up{${sel}}) < ${toString nodes}";
      "for" = "15m";
      severity = "warning";
      summary = "A Kafka node does not answer.";
      description = "Only {{ $value }} of the ${toString nodes} nodes of the ${cluster} have answered a scrape for 15 minutes. Losing another node may stop writes. Check the pods ${name}-${name}-* in namespace ${ns}.";
    };
    KafkaNoActiveController = {
      expr = "sum by (namespace, job) (${activeControllers}) != 1 or absent(${activeControllers})";
      "for" = "5m";
      severity = "critical";
      summary = "A Kafka cluster has no active controller.";
      description = "The ${cluster} has not had exactly one active controller for 5 minutes. Without one, no partition gets a new leader and no topic can change. A controller becomes active only while more than half of the ${toString config.controllers.replicas} controllers run. Check the pods ${name}-${name}-controller-* in namespace ${ns}.";
    };
    KafkaOfflinePartitions = {
      expr = "max by (namespace, job) (kafka_controller_kafkacontroller_offlinepartitionscount{${sel}}) > 0";
      "for" = "5m";
      severity = "critical";
      summary = "Partitions of a Kafka cluster have no leader.";
      description = "{{ $value }} partitions of the ${cluster} have no leader, so nobody can read or write them. Every broker that holds an up-to-date copy is down. Bring those brokers back.";
    };
    KafkaPartitionsUnderMinIsr = {
      expr = total "kafka_server_replicamanager_underminisrpartitioncount";
      "for" = "5m";
      severity = "critical";
      summary = "Partitions of a Kafka cluster refuse writes.";
      description = "{{ $value }} partitions of the ${cluster} have fewer up-to-date copies than min.insync.replicas, so producers that ask for all copies (acks=all) get an error. Check for brokers that are down or slow.";
    };
    KafkaUnderReplicatedPartitions = {
      expr = total "kafka_server_replicamanager_underreplicatedpartitions";
      "for" = "15m";
      severity = "warning";
      summary = "Partitions of a Kafka cluster lack an up-to-date copy.";
      description = "{{ $value }} partitions of the ${cluster} have had a missing or late copy for 15 minutes. Check for a broker that is down, or whose disk or network is slow.";
    };
    KafkaOfflineLogDirectory = {
      expr = "max by (namespace, job, pod) (kafka_log_logmanager_offlinelogdirectorycount{${sel}}) > 0";
      "for" = "5m";
      severity = "critical";
      summary = "A Kafka node cannot use its volume.";
      description = "The node {{ $labels.pod }} of the ${cluster} has taken its data directory offline after a disk error. Check its log and its volume.";
    };
    KafkaVolumeFilling = {
      expr = "${freeSpace} < 0.2";
      "for" = "15m";
      severity = "warning";
      summary = "A Kafka volume is over 80% full.";
      description = "The volume {{ $labels.persistentvolumeclaim }} of the ${cluster} has {{ $value | humanizePercentage }} of its space left. A Kafka node stops when its volume is full. ${volumeFix}";
    };
    KafkaVolumeAlmostFull = {
      expr = "${freeSpace} < 0.05";
      "for" = "5m";
      severity = "critical";
      summary = "A Kafka volume is almost full.";
      description = "The volume {{ $labels.persistentvolumeclaim }} of the ${cluster} has {{ $value | humanizePercentage }} of its space left. The Kafka node stops when it is full. ${volumeFix}";
    };
    KafkaEntityOperatorDown = {
      # One series for the topic operator, and one for the user operator.
      expr = "sum by (namespace, job) (up{${entityOperator}}) < 2 or absent(up{${entityOperator}})";
      "for" = "15m";
      severity = "warning";
      summary = "The topic operator or the user operator of a Kafka cluster is down.";
      description = "The topic operator or the user operator of the ${cluster} has not answered a scrape for 15 minutes. Changes to topics, or to passwords and permissions, wait. Applications that already have a login keep working. Check the Deployment ${name}-entity-operator in namespace ${ns}.";
    };
    KafkaConsumerLagUnknown = {
      expr = "time() - max by (namespace, job) (sova_last_successful_collection_timestamp_seconds{${extraMetrics}}) > 600 or absent(sova_last_successful_collection_timestamp_seconds{${extraMetrics}})";
      "for" = "15m";
      severity = "warning";
      summary = "Nothing measures consumer lag on a Kafka cluster.";
      description = "The extra metrics Deployment of the ${cluster} has not read the consumer groups for over 10 minutes, so consumer lag is unknown. Check the Deployment ${name}-extra-metrics in namespace ${ns}.";
    };
  }
  // lib.optionalAttrs (lag != null) {
    KafkaConsumerLagHigh = {
      expr = "sum by (namespace, job, consumergroup, topic) (kafka_consumergroup_lag{${extraMetrics}}) > ${toString lag}";
      "for" = "15m";
      severity = "warning";
      summary = "A Kafka consumer group is far behind.";
      description = "The consumer group {{ $labels.consumergroup }} is {{ $value }} messages behind on the topic {{ $labels.topic }} of the ${cluster}, over metrics.maxConsumerLag (${toString lag}). Check that its application runs and keeps up.";
    };
  };
} args
