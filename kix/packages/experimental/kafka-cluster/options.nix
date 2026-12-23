# Options of the kafka-cluster package.
{
  lib,
  kix,
  availability,
}:

let
  storageOptions =
    { size, what }:
    {
      size = lib.mkOption {
        type = kix.types.quantity;
        default = size;
        description = "Size of each ${what}'s volume. A larger size grows the volumes when the StorageClass allows expansion. Strimzi ignores a smaller size, and the deploy fails.";
      };
      storageClass = lib.mkOption {
        type = lib.types.nullOr lib.types.nonEmptyStr;
        default = null;
        description = "StorageClass of the volumes. Null takes the class of the `storageClasses` dependency, or the cluster's default class without one. Strimzi ignores a change for a pool that exists, and the deploy fails.";
      };
    };
in
{
  version = lib.mkOption {
    type = lib.types.strMatching "[0-9]+[.][0-9]+[.][0-9]+";
    example = "4.4.0";
    description = "Kafka version (`spec.kafka.version`), one that the operator's release runs. There is no default, so that a new Kix release never upgrades Kafka by itself.";
  };

  metadataVersion = lib.mkOption {
    type = lib.types.strMatching "[0-9]+[.][0-9]+-IV[0-9]+";
    example = "4.4-IV2";
    description = "Version of the format Kafka writes its metadata in (`spec.kafka.metadataVersion`). A new cluster takes the one of its `version` in kix/packages/experimental/strimzi-kafka-operator/kafka-versions.nix, such as `4.4-IV2` for 4.4.0. Raise it in a second deploy, after a new `version` has run well. Kafka cannot go back to a version older than its metadata version.";
  };

  controllers = {
    replicas = lib.mkOption {
      type = lib.types.enum [
        1
        3
        5
      ];
      default = kix.availability.pick availability {
        none = 1;
        pod = 3;
        node = 3;
        zone = 3;
      };
      defaultText = lib.literalExpression "kix.availability.pick availability { none = 1; pod = 3; node = 3; zone = 3; }";
      description = "Kafka nodes that keep the cluster's metadata and elect partition leaders. Three survive the loss of one, and five the loss of two. The number is fixed once the cluster exists.";
    };
    resources = kix.options.resources {
      requests = {
        cpu = "250m";
        memory = "1Gi";
      };
      limits = {
        cpu = "1";
        memory = "1Gi";
      };
    };
    storage = storageOptions {
      size = "10Gi";
      what = "controller";
    };
  };

  brokers = {
    replicas = lib.mkOption {
      type = lib.types.ints.between 1 990;
      default = kix.availability.pick availability {
        none = 1;
        pod = 3;
        node = 3;
        zone = 3;
      };
      defaultText = lib.literalExpression "kix.availability.pick availability { none = 1; pod = 3; node = 3; zone = 3; }";
      description = "Kafka nodes that store messages and serve clients. With `rebalancing.enabled`, partitions move onto a new broker, and off a broker before it goes.";
    };
    maxPerZone = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = "The most brokers one zone may hold, at availability `zone` with three zones or more. Raise it before `replicas` goes above the number of zones. A change restarts every broker, one at a time. After you remove brokers, leave it as it is: with a lower limit in the same deploy, a broker that restarts can find its zone full, and the deploy does not finish.";
    };
    resources = kix.options.resources {
      requests = {
        cpu = "500m";
        memory = "2Gi";
      };
      limits = {
        cpu = "2";
        memory = "2Gi";
      };
    };
    storage = storageOptions {
      size = "50Gi";
      what = "broker";
    };
  };

  replicationFactor = lib.mkOption {
    type = lib.types.nullOr lib.types.ints.positive;
    default = null;
    description = "Copies of each partition, for topics that do not say and for Kafka's own topics. Null means one for each broker, up to three. A change applies to new topics only.";
  };

  minInSyncReplicas = lib.mkOption {
    type = lib.types.nullOr lib.types.ints.positive;
    default = null;
    description = "Copies that must hold a message before Kafka confirms it to a producer that asks for all copies (`acks=all`). Null means one fewer than `replicationFactor`, and at least one, so that writes go on while one broker is down. Above availability `none`, a null that would mean one is refused, because Kafka would then confirm writes that only one broker has.";
  };

  brokerConfig = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.oneOf [
        lib.types.bool
        lib.types.int
        lib.types.float
        lib.types.str
      ]
    );
    default = { };
    example = {
      "log.retention.hours" = 72;
      "message.max.bytes" = 2097152;
    };
    description = "Kafka broker settings (`spec.kafka.config`), such as `log.retention.hours`. Settings that the package or Strimzi writes are refused.";
  };

  clusterCa = {
    certificate = lib.mkOption {
      type = lib.types.str;
      example = lib.literalExpression "builtins.readFile ./kafka-ca.crt";
      description = "The certificate, as PEM text, of the CA that signs the certificates of every Kafka node. It is public. Its private key comes from the `clusterCaKey` dependency.";
    };
    additionalCertificates = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Other CA certificates, as PEM text, that the Kafka nodes and the applications trust too. Needed only while you replace the CA key: the steps are at the top of kix/packages/experimental/kafka-cluster/default.nix.";
    };
  };

  maintenanceWindows = lib.mkOption {
    type = lib.types.listOf lib.types.nonEmptyStr;
    default = [ ];
    example = [ "* * 2-4 ? * SUN *" ];
    description = "When the operator may restart Kafka nodes to renew their certificates (`spec.maintenanceTimeWindows`), as Quartz cron expressions in UTC. Empty means at any time. A deploy restarts nodes at once, whatever this says.";
  };

  topicOperator.resources = kix.options.resources {
    requests = {
      cpu = "100m";
      memory = "384Mi";
    };
    limits = {
      cpu = "1";
      memory = "384Mi";
    };
  };
  userOperator.resources = kix.options.resources {
    requests = {
      cpu = "100m";
      memory = "384Mi";
    };
    limits = {
      cpu = "1";
      memory = "384Mi";
    };
  };

  rebalancing = {
    enabled = lib.mkOption {
      type = lib.types.bool;
      default = kix.availability.atLeast "node" availability;
      defaultText = lib.literalExpression ''kix.availability.atLeast "node" availability'';
      description = "Run Cruise Control, which moves partitions onto brokers you add and off brokers you remove, and changes the number of copies of a topic. Needs at least two brokers. Without it, Strimzi refuses to remove a broker that holds partitions.";
    };
    resources = kix.options.resources {
      requests = {
        cpu = "200m";
        memory = "1Gi";
      };
      limits = {
        cpu = "1";
        memory = "1Gi";
      };
    };
  };

  metrics = kix.options.monitor // {
    maxConsumerLag = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 10000;
      description = "Messages a consumer group may be behind on a topic before the alert `KafkaConsumerLagHigh` fires. Null leaves that alert out, because the right number depends on the applications.";
    };
    resources = kix.options.resources {
      requests = {
        cpu = "100m";
        memory = "256Mi";
      };
      limits = {
        cpu = "500m";
        memory = "256Mi";
      };
    };
  };

  paused = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Whether the operator leaves this Kafka alone (`strimzi.io/pause-reconciliation`). Running nodes keep running, and no change, certificate renewal, or restart happens until it is false again. A deleted cluster needs it to come back on its old volumes.";
  };

  extraControllerPool = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = {
      template.pod.priorityClassName = "data";
    };
    description = "Merged over the spec of the controllers' KafkaNodePool. Refused: `replicas`, `roles`, `resources`, and `storage`. `template.pod.topologySpreadConstraints` and `template.pod.affinity` replace the placement the package derives from the availability level, and at `node` and `zone` must still keep the nodes apart (`[K3077]`).";
  };

  extraBrokerPool = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = {
      jvmOptions = {
        "-Xms" = "6g";
        "-Xmx" = "6g";
      };
    };
    description = "Merged over the spec of the brokers' KafkaNodePool, with the same refusals as `extraControllerPool`.";
  };

  extraSpec = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = {
      extraMetrics.groupExcludeRegex = "console-consumer-.*";
    };
    description = "Merged over the Kafka resource's spec. Refused: the fields that an option of this package sets, `kafka.listeners`, `kafka.authorization`, `kafka.image`, `kafka.rack`, `kafka.brokerRackInitImage`, `kafka.jmxOptions`, `kafka.tieredStorage`, `kafka.template.clusterCaCert`, `kafkaExporter`, `watchedNamespace` of the topic and user operators, `secretPrefix` of the user operator, and the CA settings.";
  };
}
