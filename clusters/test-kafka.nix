# clusters/test-kafka.nix: Apache Kafka on Strimzi in three zones, under Cilium
# default-deny.
#
# strimzi-kafka-operator runs in strimzi-system. In `data`, `events` is a
# kafka-cluster at availability `zone`: three controllers and three brokers, one
# of each in every zone, with Cruise Control and consumer lag metrics. In
# `shop`, `orders` is a topic, `shop-kafka` is a login that may use it, and
# `probe` writes and reads a message with that login through the `kafka`
# contract.
#
# prometheus-operator installs the monitoring kinds, and
# test-kafka.rules-test.yaml beside this file tests the alert rules.
#
# The CA in dev-secrets/ (kafka-ca.crt and kafka-ca-key.sops.yaml) is for tests
# only.
#
# Build:  kix build kafka
# Kind:   scripts/kind-for-test.sh kafka
#         The cluster asks for about 6 GiB of memory. kind's default
#         StorageClass cannot grow volumes. A deploy waits at most five
#         minutes for one object, so the first one can stop while the images are
#         still being pulled. Deploy again then. The kind data pins a Kubernetes
#         1.35 node image, the newest that Strimzi 1.4.0 is tested with.

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  # Return resources with the same memory as request and limit.
  small = memory: {
    requests = {
      cpu = "100m";
      inherit memory;
    };
    limits = {
      cpu = "1";
      inherit memory;
    };
  };
in
kix.buildCluster {
  name = "test-kafka";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
    (
      { ref, ... }:
      {
        networkPolicy.enable = true;

        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        # The kind data labels one worker for each zone.
        cluster.capabilities.multiNode = true;
        cluster.capabilities.availabilityZones = [
          "a"
          "b"
          "c"
        ];

        instances.kube-system.cilium.package = packages.experimental.cilium;
        instances.monitoring.prometheus-operator.package = packages.experimental.prometheus-operator;
        instances.strimzi-system.strimzi-kafka-operator.package =
          packages.experimental.strimzi-kafka-operator;

        instances.data = {
          events = {
            package = packages.experimental.kafka-cluster;
            deps.clusterCaKey = ref.data.events-ca-key;
            config = {
              version = "4.4.0";
              metadataVersion = "4.4-IV2";
              clusterCa.certificate = builtins.readFile ./dev-secrets/kafka-ca.crt;
              controllers = {
                resources = small "512Mi";
                storage.size = "1Gi";
              };
              brokers = {
                resources = small "768Mi";
                storage.size = "2Gi";
              };
              rebalancing.resources = small "512Mi";
              brokerConfig."log.retention.hours" = 24;
              metrics.maxConsumerLag = 1000;
            };
          };
          events-ca-key = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/kafka-ca-key.sops.yaml;
              keys = [ "ca.key" ];
            };
          };
        };

        instances.shop = {
          orders = {
            package = packages.experimental.kafka-topic;
            deps.kafkaCluster = ref.data.events;
            config = {
              partitions = 3;
              config."retention.ms" = 3600000;
            };
          };
          shop-kafka = {
            package = packages.experimental.kafka-user;
            deps.kafkaCluster = ref.data.events;
            deps.password = ref.shop.shop-kafka-password;
            config = {
              topics.orders.access = [
                "read"
                "write"
              ];
              consumerGroups.probe = { };
            };
          };
          shop-kafka-password = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/kafka-user.sops.yaml;
              keys = [ "password" ];
            };
          };
          probe.package = import ./kafka-probe.nix;
        };
      }
    )
  ];
}
