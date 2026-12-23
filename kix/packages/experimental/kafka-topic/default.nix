# kafka-topic: one topic on a `kafka-cluster` Kafka, as a kafka.strimzi.io
# KafkaTopic that Strimzi's topic operator keeps in line with the Kafka.
#
# Dependencies:
#   kafkaCluster (required)   a kafka-cluster instance.
#
# Minimal instance:
#
#   instances.shop.orders = {
#     package = packages.experimental.kafka-topic;
#     config.partitions = 6;
#     deps.kafkaCluster = ref.data.events;
#   };
#
# An application gets access to the topic from its `kafka-user` instance, which
# names the topic. An application that fails without its topic can take this
# instance as a dependency (alias `kafkaTopic`) and read `out.name`, and then
# starts after the topic exists.
#
# Deleting: the topic operator deletes the topic and every message in it when its
# KafkaTopic is deleted. For an instance you removed, `kix deploy --prune` and
# `kix gc` do that, and `kix plan --prune` lists it as deleted data first. To
# remove the instance and keep the topic, first deploy it with `managed = false`.
# Do that too before you remove a whole Kafka whose volumes you want to keep: Kix
# removes its topics first, and the topic operator, which still runs, deletes
# their messages.
#
# Partitions: Kafka can add partitions and cannot remove any. Adding some sends
# many message keys to another partition from then on, so messages with one key
# are no longer in order across the change. A smaller number fails the deploy.
#
# Copies: a changed `replicas` needs `rebalancing.enabled` on the kafka-cluster,
# because Cruise Control moves the copies. The topic is ready before the move
# ends. Follow it in `status.replicasChange` of the KafkaTopic.
#
# One instance for each topic: two instances with the same topic on one Kafka
# fail the build as duplicates.
#
# `out`:
#   out.name   the topic, with an edge to the KafkaTopic.
#
# Limits: the topic's own settings go into `config` unchecked. Kafka refuses a
# wrong one, and the KafkaTopic then does not become ready.
#
# root = the KafkaTopic.

{
  scope,
  lib,
  ...
}:

let
  name = scope.instanceName;
  ns = scope.namespaceName;

  # Kafka's own rule for a topic name, apart from "." and "..".
  topicName = lib.types.strMatching "[a-zA-Z0-9._-]{1,249}";

  minInSync = "min.insync.replicas";
in
{
  meta = {
    name = "kafka-topic";
    description = "One topic on a kafka-cluster Kafka (KafkaTopic)";
    owner = "platform";
    lifecycle = "stateful";
    defaultAliases = [ "kafkaTopic" ];
  };

  assertions =
    { config, ... }:
    [
      {
        assertion =
          !(builtins.elem config.name [
            "."
            ".."
            "__cluster_metadata"
            "__consumer_offsets"
            "__share_group_state"
            "__transaction_state"
          ]);
        option = "name";
        message = "name is \"${config.name}\", which Kafka keeps for itself.";
        fix = "Set name to another topic name.";
      }
    ];

  options = {
    name = lib.mkOption {
      type = topicName;
      default = name;
      defaultText = lib.literalExpression ''"<instance>"'';
      description = "Topic name. A changed name deletes the old topic with its messages and creates an empty one.";
    };
    partitions = lib.mkOption {
      type = lib.types.ints.positive;
      example = 6;
      description = "Partitions of the topic. At most this many members of one consumer group read at the same time. The number can grow and never shrink.";
    };
    replicas = lib.mkOption {
      type = lib.types.nullOr (lib.types.ints.between 1 32767);
      default = null;
      description = "Copies of each partition. Null takes `replicationFactor` of the kafka-cluster. With two copies, Kafka confirms a write that only one broker has, unless `config` sets `min.insync.replicas`.";
    };
    config = lib.mkOption {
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
        "retention.ms" = 604800000;
        "cleanup.policy" = "compact";
      };
      description = "Topic settings (`spec.config`), such as `retention.ms`. `min.insync.replicas` comes from the kafka-cluster unless you set it here.";
    };
    managed = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether the topic operator applies this instance to Kafka. With false it leaves the topic alone, and removing the instance keeps the topic and its messages.";
    };
  };

  build =
    {
      self,
      config,
      kafkaCluster,
      ...
    }:
    let
      kafka =
        if kafkaCluster.out ? crds then
          kafkaCluster.out
        else
          scope.fail {
            dependency = "kafkaCluster";
            message = "The kafkaCluster dependency is not a kafka-cluster instance, so no topic operator runs there that could create the topic \"${config.name}\".";
            fix = "Set deps.kafkaCluster = ref.<namespace>.<instance> to a packages.experimental.kafka-cluster instance. For a Kafka that Kix does not run, remove this instance and create the topic with that Kafka's own tools.";
          };
      kafkaScope = scope.forService kafkaCluster;

      replicas = if config.replicas != null then config.replicas else kafka.replicationFactor;
      # Fewer copies than the cluster's default still have to take writes while
      # one is down.
      inSyncReplicas =
        config.config.${minInSync} or (lib.min kafka.minInSyncReplicas (lib.max 1 (replicas - 1)));

      problems =
        lib.optional (replicas > kafka.brokers) {
          option = "replicas";
          message = "replicas is ${toString replicas}, and the Kafka ${kafka.clusterName} has ${toString kafka.brokers} brokers. Kafka puts each copy of a partition on a broker of its own.";
          fix = "Set replicas to at most ${toString kafka.brokers}, or raise brokers.replicas of the kafka-cluster instance.";
        }
        ++ lib.optional (builtins.isInt inSyncReplicas && inSyncReplicas > replicas) {
          option = "config";
          message = "config sets min.insync.replicas to ${toString inSyncReplicas}, and each partition has only ${toString replicas} copies, so Kafka would refuse every write that asks for all copies.";
          fix = "Set min.insync.replicas to at most ${toString (lib.max 1 (replicas - 1))}, or remove it.";
        };

      # A topic name can hold characters that a Kubernetes name cannot, and can be
      # too long for Kix. The hash keeps apart topics that differ only in those.
      objectName =
        if
          builtins.stringLength config.name <= 100
          &&
            builtins.match "[a-z0-9]([-a-z0-9]*[a-z0-9])?([.][a-z0-9]([-a-z0-9]*[a-z0-9])?)*" config.name
            != null
        then
          config.name
        else
          let
            readable = lib.concatStrings (
              map (part: if builtins.isString part then part else "-") (
                builtins.split "[^a-z0-9]+" (lib.toLower config.name)
              )
            );
          in
          "topic-${lib.removePrefix "-" (lib.removeSuffix "-" (builtins.substring 0 80 readable))}-${
            builtins.substring 0 8 (builtins.hashString "sha256" config.name)
          }";
    in
    {
      topic =
        if problems != [ ] then
          scope.fail problems
        else
          # Named after the topic, so that two instances for one topic fail the
          # build.
          kafkaScope.mkCR kafka.crds.KafkaTopic (
            lib.optionalAttrs (!config.managed) {
              # The topic operator gives an unmanaged topic this condition in place
              # of Ready (BatchingTopicController.java upstream).
              readiness.condition = {
                type = "Unmanaged";
                status = "True";
              };
            }
            // {
              name = objectName;
              labels = {
                "strimzi.io/cluster" = kafka.clusterName;
                "app.kubernetes.io/name" = "kafka-topic";
                "app.kubernetes.io/instance" = name;
              };
              annotations = {
                # Kix accepts two objects with the same content. This makes the
                # topics of two instances differ.
                "kafka-topic-instance" = "${ns}/${name}";
              }
              // lib.optionalAttrs (!config.managed) { "strimzi.io/managed" = "false"; };
              spec = {
                topicName = config.name;
                inherit (config) partitions;
                inherit replicas;
                config = config.config // {
                  ${minInSync} = inSyncReplicas;
                };
              };
            }
          );

      root = {
        resource = self.topic;
        out.name = scope.augmentEdge [ self.topic ] config.name;
      };
    };
}
