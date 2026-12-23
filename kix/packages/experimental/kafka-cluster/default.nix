# kafka-cluster: an Apache Kafka cluster run by the Strimzi operator, as one
# kafka.strimzi.io Kafka with two KafkaNodePools.
#
# Applications do not depend on this package. Each takes a login of its own from
# a `kafka-user` instance (alias `kafka`), and a topic from `kafka-topic`.
#
# Nodes: controllers and brokers run in separate pools, `<instance>-controller`
# and `<instance>-broker`. Kafka nodes that do both jobs cannot be separated
# later without moving every partition to new brokers, so the package does not
# offer them. Kafka cannot change the number of controllers of a running cluster
# (Strimzi gives it a fixed list), so `kix deploy` stops before a changed
# `controllers.replicas`, as for any change that replaces data. Do not accept
# it: create a new cluster and copy the topics.
#
# Dependencies:
#   strimziKafkaOperator (required)
#                               a `strimzi-kafka-operator` instance.
#   clusterCaKey (required)     a secret in this namespace with the key
#                               `ca.key`: the private key, as PEM text in the
#                               PKCS #8 format, of the CA whose certificate is
#                               `clusterCa.certificate`.
#   storageClasses (optional)   the class of the volumes when a
#                               `storage.storageClass` is null.
#   prometheus (optional)       PodMonitors and alerts while `metrics.enabled`.
#
# Minimal instance:
#
#   instances.data = {
#     events = {
#       package = packages.experimental.kafka-cluster;
#       config = {
#         version = "4.4.0";
#         metadataVersion = "4.4-IV2";
#         clusterCa.certificate = builtins.readFile ./events-ca.crt;
#       };
#       deps.clusterCaKey = ref.data.events-ca-key;
#     };
#     events-ca-key = {
#       package = packages.secret;
#       config = {
#         source = ./secrets/events-ca-key.sops.yaml;   # holds `ca.key`
#         keys = [ "ca.key" ];
#       };
#     };
#   };
#
# The CA: create it once, for ten years here, and keep the key in the SOPS file:
#
#   openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes \
#     -subj "/CN=events-ca" -addext basicConstraints=critical,CA:TRUE \
#     -addext keyUsage=critical,keyCertSign,cRLSign \
#     -keyout ca.key -out events-ca.crt
#
# Before you encrypt it, the SOPS file holds the whole key as one text, as below.
# Delete the plain `ca.key` file afterwards. The page "Use SOPS-backed secrets" at
# https://kix.run/docs/ explains SOPS files.
#
#   ca.key: |
#     -----BEGIN PRIVATE KEY-----
#     ...
#     -----END PRIVATE KEY-----
#
# The operator signs a certificate for each Kafka node with it, valid for a
# year, and renews that certificate 30 days before it ends, which restarts the
# nodes one at a time (in `maintenanceWindows` when set). Applications see
# nothing of that. The operator does not renew the CA itself. The alert
# KafkaCertificateAuthorityExpiring of `strimzi-kafka-operator` fires 30 days
# before the CA ends.
#
# To renew the CA with the same key and the same subject, put the new certificate
# in `clusterCa.certificate` and deploy.
#
# To replace the key, take three deploys. Do not replace the certificate and the
# key in one deploy. The nodes would keep running, but applications that trust only
# the new certificate could open no new connection, a node that restarts could not
# join the others, and the deploy would wait until its time is up. Deploy the old
# pair again to undo it.
#   1. Add the new certificate to `clusterCa.additionalCertificates`.
#   2. Put the new key in the secret and the new certificate in
#      `clusterCa.certificate`. Leave only the old certificate in
#      `clusterCa.additionalCertificates`.
#   3. Empty `clusterCa.additionalCertificates`.
# Pass `--timeout 30m` to each deploy, and start the next one only after it
# succeeded. Each restarts every Kafka node, one at a time. A renewal and step 2
# do it twice: to trust the CA, and to use the new certificates.
#
# Kix cannot check that the key belongs to the certificate. With a wrong pair, the
# deploy waits until its time is up, with the same effect on applications as above,
# unless they still trust the old certificate, as in step 2. Deploy the old pair
# again to undo it.
#
# When `clusterCaKey` is a Secret that Kix does not write, such as a
# `packages.secret-ref`, the operator reads the one the site delivers. It must be
# named `<instance>-cluster-ca`, carry the labels
# `strimzi.io/kind=Kafka` and `strimzi.io/cluster=<instance>`, and, once its key
# has been replaced, an annotation `strimzi.io/ca-key-generation` with a number
# that changes with the key.
#
# Strimzi also has a CA for client certificates, which the operator creates and
# renews itself. Nothing in this package accepts a client certificate from it:
# applications log in with a password.
#
# Security: one listener, `tls` on port 9093, with TLS and SCRAM-SHA-512
# passwords. Kafka checks every request against the permissions of the user
# (`authorization.type: simple`), and a user without permissions can do nothing.
# Traffic between nodes and from the operators uses TLS with certificates.
#
# Access from outside the Kubernetes cluster is refused. Each broker would need
# an address of its own that clients outside can reach, with a certificate for
# it, and the package has no network policy for that.
#
# Losing a node: a topic has `replicationFactor` copies, three by default, and
# takes writes while `minInSyncReplicas` of them, two by default, are up to date,
# so one broker can go. At availability `zone` the copies of a partition are in
# different zones. The operator writes one PodDisruptionBudget for all nodes,
# which lets one go at a time, and restarts nodes one at a time itself, waiting
# for the controllers' majority and for up-to-date copies.
#
# A broker that stops cleanly, as in a restart or an upgrade, hands its partitions
# over first, and clients barely notice. When a broker or its machine dies, a
# producer waits for the lost broker's answer until its own `request.timeout.ms`
# ends, 30 seconds by default, and then sends the messages again to another
# broker. Keep the producer defaults `acks=all` and `enable.idempotence=true`, so
# that no confirmed message is lost and none is written twice.
#
# Adding and removing brokers: change `brokers.replicas`. With
# `rebalancing.enabled`, Cruise Control moves partitions onto a new broker, and
# off the last broker before it goes. The deploy does not wait for that: it ends
# while the partitions still move, and the removed broker goes some minutes later.
# Follow it with `kubectl get kafkanodepool <instance>-broker`, which lists the
# numbers of the brokers. Without `rebalancing.enabled`, Strimzi keeps a broker
# that still holds partitions, and the deploy fails with that broker running. No
# data is lost.
#
# At availability `zone`, a zone holds one broker. Before the number of brokers
# goes above the number of zones, raise `brokers.maxPerZone`, which restarts every
# broker once. Leave it there when you remove brokers again. When a deploy lowered
# it and removed brokers at once, and a broker stays Pending, raise it again and
# deploy.
#
# Availability `none` runs one controller and one broker, and is for trials. A
# higher level needs three controllers, whose number is fixed, so it means a new
# cluster. If you add brokers at `none`, set `rebalancing.enabled = true` in the
# same deploy. The only broker restarts, so writes pause for about a minute. Some
# minutes after the deploy, Cruise Control adds the new copies of your topics.
# Kafka's own topics, such as `__consumer_offsets`, keep one copy until you add
# copies with `kafka-reassign-partitions.sh`.
#
# Long changes: a new `version`, a CA step, and most changed settings restart
# every node, one at a time. Pass `--timeout 30m` to such a deploy, or more when
# the brokers hold much data. When the time is up, the deploy fails and the
# operator carries on. Follow it with `kubectl get kafka,pods`, and deploy again.
# On a small test cluster of three controllers and three brokers, a new `version`
# took 3 minutes, step 2 of a new CA key 9 minutes, and each other step 5 minutes.
#
# Storage: each node has one volume, `data-0-<instance>-<pool>-<number>`.
# Controllers are numbered from 0 and brokers from 10. A removed broker leaves its
# volume behind, and the next broker with its number takes it over. Raising
# `storage.size` grows the volumes in place when the StorageClass allows it.
# Strimzi makes no other storage change on a pool that exists: it keeps the old
# volumes, and the deploy fails.
#
# A larger size on a StorageClass that cannot grow volumes fails too, and then the
# old size does not deploy either, because Strimzi compares it with the larger
# one. When the storage driver can grow volumes, set `allowVolumeExpansion` on the
# StorageClass and deploy the larger size again. Otherwise deploy the old size,
# which fails, and write it into the annotation `strimzi.io/storage` of the
# StrimziPodSet `<instance>-<pool>` with `kubectl edit`. The operator accepts the
# old size within two minutes. No pod restarts.
#
# Deleting the instance keeps every volume (`deleteClaim: false`), and `kix plan`
# lists the Kafka as something that holds data. It also says that deleting a
# KafkaNodePool deletes its data, which is not so here. A new Kafka with the same
# name finds the old volumes, but it gets a new cluster ID, and its nodes do not
# start on them. Topics are other instances: `kix deploy --prune` removes them first, and
# with them their messages (see kafka-topic, which says how to keep them).
#
# To bring a deleted cluster back on its old volumes:
#   1. Restart the operator's Deployment. It can still be waiting for the nodes of
#      the deleted cluster, and then it does not look at a new one.
#   2. Add the instances again, with `paused = true` and the old
#      `brokers.replicas` on this one, and deploy. When the deploy says that the
#      Kafka is ready and waits for other objects, stop it with Ctrl-C. They come
#      in step 4.
#   3. Read the old ID from `cluster.id` in `meta.properties` on one of the
#      volumes, and give it to the Kafka:
#        kubectl patch kafka <instance> --subresource=status --type=merge \
#          -p '{"status":{"clusterId":"<the old ID>"}}'
#   4. Remove `paused` and deploy.
# "Recovering a deleted Kafka cluster" in Strimzi's documentation has a command
# that reads the ID, and the steps for volumes whose claims are gone too.
#
# Metadata versions: a new cluster takes the newest one of its `version`, which is
# `4.3-IV0` for Kafka 4.3.0, 4.3.1, and 4.3.2, and `4.4-IV2` for Kafka 4.4.0.
#
# Upgrading Kafka: change `version` and deploy. The operator restarts the nodes
# one at a time, and they keep the old metadata version. Going back is possible
# at this point. When the new version has run well, raise `metadataVersion` and
# deploy again. After that, a deploy with an older `metadataVersion` stops
# with `[K3398]`, and the operator refuses an older `version`: the Kafka
# keeps running, the deploy waits until its time is up, and the reason is in the
# `NotReady` condition of the Kafka. Deploy the newer `version` again.
#
# Memory: Strimzi gives a Kafka node's Java heap half of the container's memory
# limit, at most 5 GiB, and Kafka uses the rest of the memory as disk cache.
# Without a limit, the package gives the heap half of the memory request, there
# and in the helper pods.
#
# Metrics: the Kafka nodes serve them through Strimzi's metrics reporter, not
# through JMX. The extra metrics Deployment reads consumer groups and gives their
# lag (`kafka_consumergroup_lag`). Both follow `metrics.enabled` alone, so adding
# Prometheus later does not restart Kafka.
#
# Network policy: with an enforcer, the package opens the ports that the Kafka
# nodes, the operator, the topic and user operators, Cruise Control, and the
# extra metrics Deployment use between them, and nothing else. An application
# gets access to port 9093 from the Service that `kafka-user` publishes.
#
# `out`:
#   out.clusterName        the Kafka's name.
#   out.bootstrapServers   the address clients connect to first, as host:port.
#   out.caCertificate      the CA certificates clients trust, as PEM text.
#   out.crds               the operator's CRD handles, for kafka-topic and
#                          kafka-user.
#   out.brokers            the number of brokers.
#   out.replicationFactor  copies of each partition for a topic that does not
#                          say.
#   out.minInSyncReplicas  up-to-date copies a write needs.
#   out.extraImages        the images of the pods the operator creates, apart from
#                          its own.
#   out.version            the Kafka version.
#
# Alerts: with a prometheus dependency and `metrics.enabled`, a PrometheusRule
# `<instance>-alerts`, described in alerts.nix.
#
# Escape hatches: `brokerConfig` for broker settings, `extraBrokerPool` and
# `extraControllerPool`, merged over the node pools, and `extraSpec`, merged over
# the Kafka's spec. Each refuses the fields that would break what is above.
#
# Limits: one volume for each node, no tiered storage, no client certificates
# or OAuth, and no JMX. Cruise Control does not move partitions between brokers
# that stay (Strimzi calls that feature early access). Create a KafkaRebalance
# for it.
#
# root = the Kafka.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  name = scope.instanceName;
  ns = scope.namespaceName;

  # A KafkaNodePool's name must be unique in its namespace.
  controllerPool = "${name}-controller";
  brokerPool = "${name}-broker";
  # The operator names a pod <instance>-<pool>-<id>, and Kubernetes allows a pod
  # hostname 63 characters. This leaves two digits for the ID of a controller,
  # and three for the ID of a broker.
  maxNameLength = 24;

  # The numbers of the Kafka nodes in each pool. A volume belongs to one number.
  # The operator gives a new node the lowest free number of its pool's range and
  # removes the node with the highest (NodeIdAssignor.java upstream), so the
  # numbers follow from the size of the pool. Without a range they would follow
  # from the order in which nodes were added, and a deleted cluster would not
  # find its volumes again. With a range that is used up, the operator takes any
  # free number, so no pool may outgrow its range.
  nodeIds = {
    controller = "[0-9]";
    broker = "[10-999]";
  };

  clientPort = 9093;
  controlPlanePort = 9090;
  replicationPort = 9091;
  agentPort = 8443;
  metricsPort = 9404;
  cruiseControlPort = 9090;
  topicOperatorPort = 8080;
  userOperatorPort = 8081;

  tcp = port: {
    inherit port;
    protocol = "TCP";
  };

  reserved = import ./broker-config.nix;
  # The settings the package sets, with the option for each.
  ownedSettings = {
    "default.replication.factor" = "replicationFactor";
    "min.insync.replicas" = "minInSyncReplicas";
    "offsets.topic.replication.factor" = "replicationFactor";
    "transaction.state.log.replication.factor" = "replicationFactor";
    "transaction.state.log.min.isr" = "minInSyncReplicas";
    "share.coordinator.state.topic.replication.factor" = "replicationFactor";
    "share.coordinator.state.topic.min.isr" = "minInSyncReplicas";
  };
  isReserved =
    key:
    !(builtins.elem key reserved.allowed) && builtins.any (p: lib.hasPrefix p key) reserved.prefixes;

  replicationFactorOf =
    config:
    if config.replicationFactor != null then
      config.replicationFactor
    else
      lib.min 3 config.brokers.replicas;
  minInSyncReplicasOf =
    config:
    if config.minInSyncReplicas != null then
      config.minInSyncReplicas
    else
      lib.max 1 (replicationFactorOf config - 1);

  # Return the Kafka release, such as "4.4", of a version or metadata version.
  releaseOf = version: lib.versions.majorMinor (builtins.head (lib.splitString "-" version));

  # Kafka's Prometheus metrics that Strimzi's reporter gives by default
  # (KafkaBrokerConfigurationBuilder.java upstream), and the count of data
  # directories that failed, which that list leaves out. A list in the resource
  # replaces the default one.
  metricNames = [
    "kafka_cluster_partition.*"
    "kafka_controller_controllerstats_uncleanleaderelectionspersec"
    "kafka_controller_kafkacontroller.*"
    "kafka_log_log_size"
    "kafka_log_logmanager_offlinelogdirectorycount"
    "kafka_network_requestmetrics.*"
    "kafka_network_socketserver_networkprocessoravgidlepercent"
    "kafka_server_app_info.*"
    "kafka_server_brokertopicmetrics.*"
    "kafka_server_kafkarequesthandlerpool_requesthandleravgidlepercent"
    "kafka_server_kafkaserver_brokerstate"
    "kafka_server_kafkaserver_clusterid"
    "kafka_server_kafkaserver_linux.*"
    "kafka_server_raft.*"
    "kafka_server_replicamanager.*"
    "kafka_server_request_queue_size"
    "kafka_server_socket_server.*"
  ];
in
{
  meta = {
    name = "kafka-cluster";
    description = "Apache Kafka cluster run by the Strimzi operator (Kafka and KafkaNodePool)";
    owner = "platform";
    defaultAliases = [ "kafkaCluster" ];
    lifecycle = "stateful";
    warnings.metadataVersionBehind.description = "`metadataVersion` is of an older Kafka release than `version`, so an upgrade is not finished";
    warnings.paused.description = "`paused` is true, so the operator does not look after this Kafka";
  };

  assertions =
    { config, ... }:
    let
      brokers = config.brokers.replicas;
      replicas = replicationFactorOf config;
      inSync = minInSyncReplicasOf config;
      settings = builtins.attrNames config.brokerConfig;
      ownedHere = builtins.filter (k: ownedSettings ? ${k}) settings;
      reservedHere = builtins.filter isReserved settings;
      survivesNode = kix.availability.atLeast "pod" availability;
      certificates = [ config.clusterCa.certificate ] ++ config.clusterCa.additionalCertificates;
      isCertificate =
        text:
        let
          trimmed = lib.trim text;
        in
        lib.hasPrefix "-----BEGIN CERTIFICATE-----" trimmed
        && lib.hasSuffix "-----END CERTIFICATE-----" trimmed
        && builtins.length (lib.splitString "-----BEGIN " trimmed) == 2;
    in
    [
      {
        assertion = builtins.stringLength name <= maxNameLength;
        message = "The instance name \"${name}\" is ${toString (builtins.stringLength name)} characters. The Strimzi operator puts it into the names of pods twice, which leaves ${toString maxNameLength} characters for it.";
        fix = "Shorten the instance name to at most ${toString maxNameLength} characters.";
      }
      {
        assertion = builtins.match "[a-z]([-a-z0-9]*[a-z0-9])?" name != null;
        message = "The Strimzi operator names a Service \"${name}-kafka-bootstrap\" after this instance, and Kubernetes does not accept that name for a Service.";
        fix = "Rename the instance. Use lowercase letters, digits, and dashes, and start with a letter.";
      }
      {
        assertion = replicas <= brokers;
        option = "replicationFactor";
        message = "replicationFactor is ${toString replicas}, and the cluster has ${toString brokers} `brokers.replicas`. Kafka puts each copy of a partition on a broker of its own, so it could create no topic.";
        fix = "Set replicationFactor to at most ${toString brokers}, or raise brokers.replicas.";
      }
      {
        assertion = inSync <= replicas;
        option = "minInSyncReplicas";
        message = "minInSyncReplicas is ${toString inSync}, and each partition has only ${toString replicas} copies (replicationFactor), so Kafka would refuse every write that asks for all copies.";
        fix = "Set minInSyncReplicas to at most ${toString (lib.max 1 (replicas - 1))}.";
      }
      {
        assertion = !survivesNode || config.controllers.replicas >= 3;
        option = "controllers.replicas";
        message = "controllers.replicas is 1 at availability \"${availability}\". While its only controller restarts, the cluster cannot elect partition leaders.";
        fix = "Set controllers.replicas to 3, or set availability = \"none\" on this instance.";
      }
      {
        assertion = !survivesNode || inSync != replicas;
        option = if config.brokers.replicas < 2 then "brokers.replicas" else "minInSyncReplicas";
        message = "Each partition has ${toString replicas} copies, and a write needs ${toString inSync} of them (minInSyncReplicas). At availability \"${availability}\" writes must go on while one broker restarts, and here they would stop.";
        fix = "Use at least 3 for brokers.replicas and replicationFactor, with 2 for minInSyncReplicas. Or set availability = \"none\" on this instance.";
      }
      {
        assertion = !survivesNode || config.minInSyncReplicas != null || replicas != 2;
        option = "minInSyncReplicas";
        message = "Each partition has 2 copies (replicationFactor), so minInSyncReplicas defaults to 1. Kafka would confirm a write that only one broker has, and lose it when that broker loses its disk.";
        fix = "Use at least 3 for brokers.replicas and replicationFactor. To accept the risk, set minInSyncReplicas = 1.";
      }
      {
        assertion = !config.rebalancing.enabled || brokers >= 2;
        option = "rebalancing.enabled";
        message = "rebalancing.enabled is true, and the cluster has one broker. Cruise Control needs at least two.";
        fix = "Set rebalancing.enabled = false, or raise brokers.replicas.";
      }
      {
        assertion = ownedHere == [ ];
        option = "brokerConfig";
        message = "brokerConfig sets ${lib.concatStringsSep ", " ownedHere}, which the package sets from its own options.";
        fix = lib.concatMapStringsSep " " (
          k: "Remove ${k}, and set ${ownedSettings.${k}} instead."
        ) ownedHere;
      }
      {
        assertion = reservedHere == [ ];
        option = "brokerConfig";
        message = "brokerConfig sets ${lib.concatStringsSep ", " reservedHere}. Strimzi writes these settings itself, and ignores them here.";
        fix = "Remove ${lib.concatStringsSep ", " reservedHere} from brokerConfig.";
      }
      {
        assertion = !(config.brokerConfig ? "allow.everyone.if.no.acl.found");
        option = "brokerConfig";
        message = "brokerConfig sets allow.everyone.if.no.acl.found, which can open every topic without its own permissions to every user.";
        fix = "Remove it, and give each application its permissions in its kafka-user instance.";
      }
      {
        assertion = builtins.all isCertificate certificates;
        option =
          if isCertificate config.clusterCa.certificate then
            "clusterCa.additionalCertificates"
          else
            "clusterCa.certificate";
        # The text is not quoted here, because it could be the private key.
        message = "An entry of clusterCa is not one certificate in PEM text, from \"-----BEGIN CERTIFICATE-----\" to \"-----END CERTIFICATE-----\".";
        fix = "Write one CA certificate in clusterCa.certificate, for example with builtins.readFile, and one in each entry of clusterCa.additionalCertificates. The private key belongs in the secret of the clusterCaKey dependency only.";
      }
    ];

  warnings =
    { config, ... }:
    lib.optional (lib.versionOlder (releaseOf config.metadataVersion) (releaseOf config.version)) {
      rule = "metadataVersionBehind";
      option = "metadataVersion";
      message = "metadataVersion is \"${config.metadataVersion}\", and version is \"${config.version}\". Kafka runs, without the features of the new release that need its metadata version, and you can still go back to the old release.";
      fix = "When Kafka ${config.version} has run well, set metadataVersion to the newest one of Kafka ${releaseOf config.version} and deploy. You cannot go back to the old release after that.";
    }
    ++ lib.optional config.paused {
      rule = "paused";
      option = "paused";
      message = "paused is true, so the Strimzi operator changes nothing on this Kafka. It also renews no certificates. Each node's certificate lasts a year, and when it ends, the nodes and applications refuse to connect.";
      fix = "Set paused = false as soon as the work that needs the pause is done.";
    };

  options = import ./options.nix { inherit lib kix availability; };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        strimziKafkaOperator,
        clusterCaKey,
        storageClasses ? null,
        prometheus ? null,
        ...
      }:
      let
        operator =
          if strimziKafkaOperator.out ? operandSelectors then
            strimziKafkaOperator.out
          else
            scope.fail {
              dependency = "strimziKafkaOperator";
              message = "The strimziKafkaOperator dependency is not a strimzi-kafka-operator instance (for example, because it uses kix.mkImport), so Kix cannot create the Kafka resource.";
              fix = "Set deps.strimziKafkaOperator = ref.<namespace>.<instance> to a packages.experimental.strimzi-kafka-operator instance.";
            };
        operatorScope = scope.forService strimziKafkaOperator;

        kafkaVersion =
          operator.kafkaVersions.${config.version} or (scope.fail {
            option = "version";
            message = "version is \"${config.version}\". Strimzi ${toString operator.version} runs Kafka ${lib.concatStringsSep ", " (builtins.attrNames operator.kafkaVersions)}.";
            fix = "Set version to one of those. To move an existing cluster off a version that a new operator release has dropped, first upgrade Kafka with the old operator release.";
          });
        metadataVersion =
          if builtins.compareVersions config.metadataVersion kafkaVersion.metadataVersion > 0 then
            scope.fail {
              option = "metadataVersion";
              message = "metadataVersion is \"${config.metadataVersion}\", which is newer than Kafka ${config.version} knows.";
              fix = "Set metadataVersion to \"${kafkaVersion.metadataVersion}\" or older, or raise version.";
            }
          else
            config.metadataVersion;

        replicationFactor = replicationFactorOf config;
        minInSyncReplicas = minInSyncReplicasOf config;
        rebalancing = config.rebalancing.enabled;
        metricsOn = config.metrics.enabled;

        # The CA. The operator restarts the nodes when a generation differs from
        # the one it saw last (CaReconciler.java upstream), so both follow from
        # the certificates, and nobody has to count.
        generationOf =
          text: toString (lib.fromHexString (builtins.substring 0 7 (builtins.hashString "sha256" text)));
        caCertificate = lib.trim config.clusterCa.certificate + "\n";
        additionalCertificates = map (c: lib.trim c + "\n") config.clusterCa.additionalCertificates;
        trustedCertificates = lib.concatStrings ([ caCertificate ] ++ additionalCertificates);
        caLabels = {
          "strimzi.io/kind" = "Kafka";
          "strimzi.io/cluster" = name;
        };
        caKeyName = "${name}-cluster-ca";
        caKey = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "clusterCaKey";
          dep = clusterCaKey;
          keys = [ "ca.key" ];
        };
        caKeySops = caKey.out.sops or null;

        storageClassOf =
          storage:
          if storage.storageClass != null then
            storage.storageClass
          else if storageClasses != null then
            storageClasses.out.storageClassName
          else
            null;

        mib = 1024 * 1024;
        # Return the JVM options of a container. Strimzi sizes the heap from the
        # memory limit. Without one it would read the node's memory.
        heapOf =
          option: resources:
          let
            request = resources.requests.memory or null;
            heap = "${toString (lib.min (5 * 1024) (kix.parseQuantity "memory" request / 2 / mib))}m";
          in
          if (resources.limits.memory or null) != null then
            { }
          else if request == null then
            scope.fail {
              inherit option;
              message = "${option} sets no memory limit and no memory request, so Kix cannot choose the size of Kafka's Java heap.";
              fix = "Set ${option}.requests.memory, and ${option}.limits.memory to cap it.";
            }
          else
            {
              jvmOptions = {
                "-Xms" = heap;
                "-Xmx" = heap;
              };
            };

        withHeap = option: resources: { inherit resources; } // heapOf option resources;

        zones = clusterConfig.cluster.capabilities.availabilityZones or null;
        topology = clusterConfig.cluster.topology;
        # A partition's copies and the controllers' majority need three zones.
        # With fewer, or none declared, a zone holds one node of each pool.
        zoneCount = if builtins.isList zones then builtins.length zones else 3;
        rackAware = availability == "zone" && builtins.elem topology.zoneKey topology.failureDomainKeys;

        # Build one KafkaNodePool. What the operator does with it shows on the
        # Kafka.
        mkPool =
          {
            pool,
            role,
            what,
            extraOption,
            settings,
            maxPerZone,
            annotations ? { },
            terminationGracePeriodSeconds,
          }:
          let
            inherit (settings) replicas storage;
            podLabels = operator.operandSelectors.pool name pool;
            storageClass = storageClassOf storage;
            replicasPerDomain =
              if rackAware && maxPerZone > 1 then
                {
                  count = maxPerZone;
                  reason = "${toString maxPerZone} ${what} may share a zone, and Kafka keeps the copies of a partition in different zones";
                }
              else
                null;
            spread = lib.optionals (replicas > 1) (
              kix.availability.spreadConstraints {
                level = availability;
                selector = podLabels;
                inherit topology replicasPerDomain;
              }
              # The limit above allows two full zones and an empty one.
              ++ lib.optional (replicasPerDomain != null) {
                topologyKey = topology.zoneKey;
                maxSkew = 1;
                whenUnsatisfiable = "ScheduleAnyway";
                nodeTaintsPolicy = "Honor";
                labelSelector.matchLabels = podLabels;
              }
            );
            spec =
              kix.mergeGuarded
                {
                  inherit scope;
                  option = extraOption;
                  object = {
                    kind = "KafkaNodePool";
                    name = pool;
                    namespace = ns;
                  };
                  locked =
                    let
                      group = "${role}s";
                    in
                    [
                      [ "roles" ]
                    ]
                    ++
                      map
                        (field: {
                          path = [ field ];
                          use = "${group}.${field}";
                        })
                        [
                          "replicas"
                          "resources"
                          "storage"
                        ];
                }
                (
                  {
                    inherit replicas;
                    roles = [ role ];
                    inherit (settings) resources;
                    storage = {
                      type = "jbod";
                      volumes = [
                        (
                          {
                            id = 0;
                            type = "persistent-claim";
                            size = toString storage.size;
                            kraftMetadata = "shared";
                            deleteClaim = false;
                          }
                          // lib.optionalAttrs (storageClass != null) { class = storageClass; }
                        )
                      ];
                    };
                    template.pod = {
                      inherit terminationGracePeriodSeconds;
                      enableServiceLinks = false;
                    }
                    // lib.optionalAttrs (spread != [ ]) { topologySpreadConstraints = spread; };
                  }
                  // heapOf "${role}s.resources" settings.resources
                )
                config.${extraOption};
            problems = kix.availability.operandProblems {
              level = availability;
              what = "The ${what} of the Kafka cluster `${name}`";
              option = extraOption;
              inherit replicas podLabels zones;
              podSpec = builtins.intersectAttrs {
                topologySpreadConstraints = null;
                affinity = null;
                schedulerName = null;
              } spec.template.pod;
              namespace = ns;
              inherit topology replicasPerDomain;
            };
          in
          if problems != [ ] then
            scope.fail problems
          else
            scope.mkCR operator.crds.KafkaNodePool ({
              name = pool;
              labels."strimzi.io/cluster" = name;
              annotations = annotations // {
                "strimzi.io/next-node-ids" = nodeIds.${role};
              };
              inherit spec;
            });

        # The operator updates the status of the Kafka when its pods run, and
        # Kix waits for that only after a change to the Kafka's spec. The CA and
        # the pools are other objects, so this puts a digest of them into the
        # spec. The field is a template for a Secret that the operator writes
        # only when it creates the CA itself (CaProvider.java upstream), so here
        # it has no other effect.
        inputsDigest = builtins.hashString "sha256" (
          builtins.toJSON [
            trustedCertificates
            (if caKeySops != null then caKeySops.digest else null)
            self.controllers.out.contentHash
            self.brokers.out.contentHash
          ]
        );

        spec =
          if lib.hasAttrByPath [ "kafka" "listeners" ] config.extraSpec then
            scope.fail {
              option = "extraSpec";
              message = "extraSpec sets kafka.listeners. This package has one listener, for applications in the Kubernetes cluster, and does not support access to Kafka from outside it or through other listeners.";
              fix = "Remove kafka.listeners from extraSpec. Run applications that use this Kafka in the Kubernetes cluster, and give each a kafka-user instance.";
            }
          else
            kix.mergeGuarded
              {
                inherit scope;
                locked =
                  map (lib.splitString ".") [
                    "clientsCa.generateCertificateAuthority"
                    "clientsCa.type"
                    "entityOperator.topicOperator.watchedNamespace"
                    "entityOperator.userOperator.secretPrefix"
                    "entityOperator.userOperator.watchedNamespace"
                    "kafka.authorization"
                    "kafka.brokerRackInitImage"
                    "kafka.image"
                    "kafka.jmxOptions"
                    "kafka.rack"
                    "kafka.template.clusterCaCert"
                    "kafka.tieredStorage"
                    "kafkaExporter"
                  ]
                  ++
                    lib.mapAttrsToList
                      (path: use: {
                        path = lib.splitString "." path;
                        inherit use;
                      })
                      {
                        "clusterCa" = "clusterCa";
                        "entityOperator.topicOperator.resources" = "topicOperator.resources";
                        "entityOperator.userOperator.resources" = "userOperator.resources";
                        "kafka.config" = "brokerConfig";
                        "kafka.metadataVersion" = "metadataVersion";
                        "kafka.metricsConfig" = "metrics.enabled";
                        "kafka.version" = "version";
                        "maintenanceTimeWindows" = "maintenanceWindows";
                        ${if rebalancing then "cruiseControl.resources" else "cruiseControl"} =
                          if rebalancing then "rebalancing.resources" else "rebalancing.enabled";
                        ${if metricsOn then "extraMetrics.resources" else "extraMetrics"} =
                          if metricsOn then "metrics.resources" else "metrics.enabled";
                      };
              }
              (
                {
                  kafka = {
                    inherit (config) version;
                    inherit metadataVersion;
                    listeners = [
                      {
                        name = "tls";
                        port = clientPort;
                        type = "internal";
                        tls = true;
                        authentication.type = "scram-sha-512";
                      }
                    ];
                    authorization.type = "simple";
                    template.clusterCaCert.metadata.annotations."kafka-cluster-inputs" = inputsDigest;
                    config = {
                      "default.replication.factor" = replicationFactor;
                      "min.insync.replicas" = minInSyncReplicas;
                      "offsets.topic.replication.factor" = replicationFactor;
                      "transaction.state.log.replication.factor" = replicationFactor;
                      "transaction.state.log.min.isr" = minInSyncReplicas;
                      "share.coordinator.state.topic.replication.factor" = replicationFactor;
                      "share.coordinator.state.topic.min.isr" = minInSyncReplicas;
                      # A typing error in a topic name would otherwise create a
                      # topic that no kafka-topic instance knows.
                      "auto.create.topics.enable" = false;
                    }
                    // config.brokerConfig;
                  }
                  // lib.optionalAttrs rackAware {
                    rack = {
                      type = "topology-label";
                      topologyKey = topology.zoneKey;
                    };
                  }
                  // lib.optionalAttrs metricsOn {
                    metricsConfig = {
                      type = "strimziMetricsReporter";
                      values.allowList = metricNames;
                    };
                  };
                  clusterCa.generateCertificateAuthority = false;
                  entityOperator = {
                    topicOperator = withHeap "topicOperator.resources" config.topicOperator.resources;
                    userOperator = withHeap "userOperator.resources" config.userOperator.resources // {
                      # The user operator writes a Secret for each user, named
                      # after the user. The prefix keeps it apart from every
                      # other Secret of the namespace.
                      secretPrefix = "${name}-user-";
                    };
                  };
                }
                // lib.optionalAttrs (config.maintenanceWindows != [ ]) {
                  maintenanceTimeWindows = config.maintenanceWindows;
                }
                // lib.optionalAttrs rebalancing {
                  cruiseControl = withHeap "rebalancing.resources" config.rebalancing.resources // {
                    autoRebalance = [
                      { mode = "add-brokers"; }
                      { mode = "remove-brokers"; }
                    ];
                  };
                }
                // lib.optionalAttrs metricsOn {
                  extraMetrics = withHeap "metrics.resources" config.metrics.resources // {
                    # Required, and it has no fields yet.
                    prometheusEndpoint = { };
                  };
                }
              )
              config.extraSpec;

        selectors = lib.mapAttrs (_: selector: selector name) (
          removeAttrs operator.operandSelectors [ "pool" ]
        );
        bootstrapServer = "${self.bootstrapService.out.fqdn}:${toString clientPort}";

        # Read only when the scope has an enforcer (kix.operandPolicy).
        netpol = scope.networkPolicyEnforcer.netpol;
        toPods =
          sourceNamespace: selector: ports:
          netpol.mkServiceEgressRule {
            inherit selector sourceNamespace;
            namespace = ns;
            ports = map tcp ports;
          };
        fromPods =
          callerNamespace: callerSelector: ports:
          netpol.mkCallerIngressRule {
            inherit callerSelector callerNamespace;
            ports = map tcp ports;
          };
        fromOperator = fromPods operatorScope.namespaceName operator.podSelector;
        operandPolicy =
          suffix: args:
          kix.operandPolicy (
            {
              inherit scope;
              name = "${name}-${suffix}";
              operandOf = self.cluster;
            }
            // args
          );

        monitored = metricsOn && prometheus != null;
        mkPodMonitor =
          suffix: selector: ports:
          if monitored then
            prometheus.out.mkPodMonitor scope {
              name = "${name}-${suffix}";
              spec = {
                selector.matchLabels = selector;
                # The rule for the scrape needs the number, because Kix does not
                # see the pods the operator creates.
                podMetricsEndpoints = map (
                  portNumber:
                  {
                    inherit portNumber;
                  }
                  // lib.optionalAttrs (config.metrics.interval != null) { inherit (config.metrics) interval; }
                ) ports;
              };
              requires = [ self.cluster ];
            }
          else
            null;
      in
      {
        clusterCaCertificate = scope.mkSecret {
          name = "${name}-cluster-ca-cert";
          stringData = {
            "ca.crt" = caCertificate;
          }
          # The operator trusts every key that ends in .crt.
          // builtins.listToAttrs (
            lib.imap1 (i: lib.nameValuePair "additional-${toString i}.crt") additionalCertificates
          );
          plainKeys = [
            "ca.crt"
          ]
          ++ lib.imap1 (i: _: "additional-${toString i}.crt") additionalCertificates;
          labels = caLabels;
          annotations."strimzi.io/ca-cert-generation" = generationOf trustedCertificates;
          meta = {
            classification = "public";
            rotationPolicy = "manual";
          };
        };

        clusterCaPrivateKey =
          if caKeySops != null then
            scope.mkSecret {
              name = caKeyName;
              keys = [ "ca.key" ];
              inherit (caKeySops) source;
              labels = caLabels;
              annotations."strimzi.io/ca-key-generation" = generationOf caCertificate;
              meta = {
                classification = "credential";
                rotationPolicy = "manual";
              };
            }
          # Only a Secret that Kix writes has a content hash.
          else if caKey.out.name == caKeyName && !(caKey.out ? contentHash) then
            scope.mkSecretRef {
              name = caKeyName;
              keys = [ "ca.key" ];
            }
          else
            scope.fail {
              dependency = "clusterCaKey";
              message = "The clusterCaKey dependency is the Secret \"${caKey.out.name}\". The Strimzi operator reads the CA key only from a Secret named \"${caKeyName}\" with labels that name this Kafka.";
              fix = "Put the key in a packages.secret instance with a SOPS `source`, and Kix writes the Secret the operator reads. To deliver the Secret yourself, name it \"${caKeyName}\", with the labels strimzi.io/kind=Kafka and strimzi.io/cluster=${name}, and point a packages.secret-ref instance at it.";
            };

        controllers = mkPool {
          pool = controllerPool;
          role = "controller";
          what = "controllers";
          extraOption = "extraControllerPool";
          settings = config.controllers;
          # Their number never changes, so neither does this limit.
          maxPerZone = if zoneCount < 3 then 1 else (config.controllers.replicas + zoneCount - 1) / zoneCount;
          terminationGracePeriodSeconds = 60;
          annotations."kafka-controller-quorum-size" = toString config.controllers.replicas;
        };

        brokers =
          let
            inherit (config.brokers) replicas maxPerZone;
            brokersPerZone = if zoneCount < 3 then 1 else maxPerZone;
          in
          if rackAware && zoneCount >= 3 && replicas > zoneCount * maxPerZone then
            scope.fail {
              option = "brokers.maxPerZone";
              message = "brokers.replicas is ${toString replicas}, and the cluster declares ${toString zoneCount} zones that may hold ${toString maxPerZone} each (brokers.maxPerZone), so ${
                toString (replicas - zoneCount * maxPerZone)
              } would never start.";
              fix = "Set brokers.maxPerZone to ${
                toString ((replicas + zoneCount - 1) / zoneCount)
              }. Kafka still keeps the copies of a partition in different zones.";
            }
          else
            mkPool {
              pool = brokerPool;
              role = "broker";
              what = "brokers";
              extraOption = "extraBrokerPool";
              settings = config.brokers;
              # An option, and not worked out from the number of brokers. The limit
              # also counts a broker that is on its way out, so a limit that fell
              # with the number would stop another broker of its zone from starting
              # again, and Strimzi removes no broker while one is down.
              maxPerZone = brokersPerZone;
              # A broker hands over every partition it leads before it stops, and
              # starts slowly after it was killed.
              terminationGracePeriodSeconds = 120;
            };

        # The Kafka comes after its pools. The operator refuses a Kafka without
        # both, and with an old pool it could report the Kafka as ready before the
        # change to the pool.
        cluster = scope.mkCR operator.crds.Kafka (
          {
            inherit name spec;
            # Kafka goes back to an older release only while the metadata
            # version stays (proc-downgrade-kafka-kraft.adoc in Strimzi).
            dataVersion = metadataVersion;
            requires = [
              self.clusterCaCertificate
              self.clusterCaPrivateKey
              self.controllers
              self.brokers
            ];
          }
          // lib.optionalAttrs config.paused {
            annotations."strimzi.io/pause-reconciliation" = "true";
            readiness = {
              condition = {
                type = "ReconciliationPaused";
                status = "True";
              };
              # The operator repeats the generation of its last full reconcile
              # while the Kafka is paused, and 0 for a new one.
              observedGeneration = false;
            };
          }
          # The operator keeps a removed broker while it holds partitions. Cruise
          # Control moves them, and without it nothing does.
          // lib.optionalAttrs (!config.paused && !rebalancing) {
            readiness = operator.kafkaReadiness // {
              failed = operator.kafkaReadiness.failed ++ [
                {
                  condition = {
                    type = "Warning";
                    status = "True";
                    reason = "ScaleDownPreventionCheck";
                  };
                }
              ];
            };
          }
        );

        # The operator's Service for the brokers.
        bootstrapService = scope.mkServiceRef {
          name = "${name}-kafka-bootstrap";
          selector = selectors.brokers;
          ports = [ (tcp clientPort) ];
          requires = [ self.cluster ];
        };

        # The policies follow the ones Strimzi writes when it is allowed to
        # (generateNetworkPolicy in KafkaCluster.java and CruiseControl.java
        # upstream), without its open listener and metrics ports.
        kafkaPolicy = operandPolicy "kafka" {
          selector = selectors.kafka;
          ingress = [
            (fromPods ns selectors.kafka [
              controlPlanePort
              replicationPort
            ])
            (fromOperator [
              controlPlanePort
              replicationPort
              agentPort
            ])
            (fromPods ns selectors.entityOperator [ replicationPort ])
          ]
          ++ lib.optional rebalancing (fromPods ns selectors.cruiseControl [ replicationPort ])
          ++ lib.optional metricsOn (fromPods ns selectors.extraMetrics [ replicationPort ]);
          egress = [
            netpol.dnsEgressRule
            # The nodes read their certificates from Secrets, and their zone
            # from the Node.
            netpol.apiServerEgressRule
            (toPods ns selectors.kafka [
              controlPlanePort
              replicationPort
            ])
          ];
        };
        entityOperatorPolicy = operandPolicy "entity-operator" {
          selector = selectors.entityOperator;
          egress = [
            netpol.dnsEgressRule
            netpol.apiServerEgressRule
            (toPods ns selectors.kafka [ replicationPort ])
          ]
          # The topic operator asks Cruise Control to change the number of
          # copies of a topic.
          ++ lib.optional rebalancing (toPods ns selectors.cruiseControl [ cruiseControlPort ]);
        };
        cruiseControlPolicy =
          if rebalancing then
            operandPolicy "cruise-control" {
              selector = selectors.cruiseControl;
              ingress = [
                (fromOperator [ cruiseControlPort ])
                (fromPods ns selectors.entityOperator [ cruiseControlPort ])
              ];
              egress = [
                netpol.dnsEgressRule
                (toPods ns selectors.kafka [ replicationPort ])
              ];
            }
          else
            null;
        extraMetricsPolicy =
          if metricsOn then
            operandPolicy "extra-metrics" {
              selector = selectors.extraMetrics;
              egress = [
                netpol.dnsEgressRule
                netpol.apiServerEgressRule
                (toPods ns selectors.kafka [ replicationPort ])
              ];
            }
          else
            null;
        # The other end of the operator's rules, in the operator's namespace.
        operatorPolicy = kix.operandPolicy {
          scope = operatorScope;
          name = "${ns}-${name}-operator-egress";
          operandOf = null;
          selector = operator.podSelector;
          egress = [
            (toPods operatorScope.namespaceName selectors.kafka [
              controlPlanePort
              replicationPort
              agentPort
            ])
          ]
          ++ lib.optional rebalancing (
            toPods operatorScope.namespaceName selectors.cruiseControl [ cruiseControlPort ]
          );
        };

        kafkaMonitor = mkPodMonitor "kafka" selectors.kafka [ metricsPort ];
        entityOperatorMonitor = mkPodMonitor "entity-operator" selectors.entityOperator [
          topicOperatorPort
          userOperatorPort
        ];
        extraMetricsMonitor = mkPodMonitor "extra-metrics" selectors.extraMetrics [ metricsPort ];

        root = {
          resource = self.cluster;
          requires = [
            self.controllers
            self.brokers
            self.bootstrapService
          ]
          ++ builtins.filter (r: r != null) [
            self.kafkaPolicy
            self.entityOperatorPolicy
            self.cruiseControlPolicy
            self.extraMetricsPolicy
            self.operatorPolicy
          ];
          out = {
            clusterName = self.cluster.out.name;
            bootstrapServers = [ bootstrapServer ];
            caCertificate = trustedCertificates;
            crds = { inherit (operator.crds) KafkaTopic KafkaUser; };
            brokers = config.brokers.replicas;
            inherit replicationFactor minInSyncReplicas;
            extraImages = lib.unique (
              [ kafkaVersion.image ] ++ lib.optional (rebalancing || metricsOn) operator.helperImage
            );
            inherit (config) version;
          };
        };
      }
    )

    ./alerts.nix
  ];
}
