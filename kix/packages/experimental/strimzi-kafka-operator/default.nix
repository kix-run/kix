# strimzi-kafka-operator: the Strimzi cluster operator, which runs Apache Kafka
# clusters declared as kafka.strimzi.io Kafka and KafkaNodePool resources, with
# their topics and users.
#
# The package applies Strimzi's ten CustomResourceDefinitions (crds/), its
# ClusterRoles (rbac/), a ServiceAccount, the logging ConfigMap, and the
# operator Deployment, all from the same release. The operator watches every
# namespace. It has no admission webhook.
#
# Dependencies:
#   prometheus (optional)  a metrics Service and ServiceMonitor for the
#                          operator's metrics (TCP 8080), and alerts, while
#                          `metrics.enabled`.
#
# Minimal instance:
#
#   instances.strimzi-system.strimzi-kafka-operator = {
#     package = packages.experimental.strimzi-kafka-operator;
#   };
#
# A cluster runs one instance (`conflictsWith`): the definitions are
# cluster-wide, the operator binds three ClusterRoles by fixed names, and two
# operators that watch every namespace would both reconcile each Kafka.
#
# Network policy: the operator writes none (STRIMZI_NETWORK_POLICY_GENERATION
# is false). Its own policies leave the client listeners and the metrics ports
# open to every pod. kafka-cluster writes the policies for its pods and for the
# operator's traffic to them. The operator itself needs the API server.
#
# Pod security: the operator gives the pods it creates Strimzi's `restricted`
# security context (STRIMZI_POD_SECURITY_PROVIDER_CLASS).
#
# `out`:
#   out.crds.<Kind>           the CRD handles for scope.mkCR. Use kafka-cluster,
#                             kafka-topic, and kafka-user rather than building a
#                             Kafka, KafkaNodePool, KafkaTopic, or KafkaUser
#                             directly.
#   out.operandSelectors.kafka kafkaName
#   out.operandSelectors.brokers kafkaName
#   out.operandSelectors.pool kafkaName poolName
#   out.operandSelectors.entityOperator kafkaName
#   out.operandSelectors.cruiseControl kafkaName
#   out.operandSelectors.extraMetrics kafkaName
#                             the labels of the pods the operator creates for a
#                             Kafka: every Kafka node, the brokers, the nodes of
#                             one KafkaNodePool, and the three helper
#                             Deployments.
#   out.kafkaVersions         the Kafka versions this release runs, each with
#                             `image` and `metadataVersion`.
#   out.kafkaReadiness        the `readiness` of a Kafka, for a package that adds
#                             a failure to it.
#   out.podSelector           the operator pods' labels.
#   out.helperImage           the image of Cruise Control and of the extra
#                             metrics Deployment, for every Kafka version.
#   out.version               the operator version `image.tag` names.
#
# Replicas: one at availability none and pod, two from node up. The replicas
# elect a leader through the Lease `strimzi-cluster-operator`.
#
# Alerts: with a prometheus dependency and `metrics.enabled`, a
# PrometheusRule `<instance>-alerts` selects the metrics Service's series.
#   StrimziOperatorDown (warning)
#                             no operator replica answers a scrape. Running
#                             Kafka clusters keep serving; changes, certificate
#                             renewals, and pod restarts by the operator stop.
#   StrimziReconcileErrors (warning)
#                             reconciles of a kind fail.
#   StrimziReconcileStuck (warning)
#                             one reconcile has run for more than an hour.
#   KafkaCertificateAuthorityExpiring (warning)
#                             the certificate of a cluster CA expires within 30
#                             days. The site renews it (see kafka-cluster).
#   KafkaCertificateAuthorityExpiresSoon (critical)
#                             a cluster or clients CA expires within 7 days.
#
# Escape hatches: `env` (operator variables such as STRIMZI_LOG_LEVEL or
# STRIMZI_FULL_RECONCILIATION_INTERVAL_MS), `kafkaRepository` for a mirror of
# the Kafka images, and the instance's `partsOverlays`.
#
# Limits: the metrics endpoint is plain HTTP, as upstream ships it. The
# ClusterRoles, taken from upstream as they are, let the operator read and write
# Secrets and create pods in every namespace, so whoever controls the operator
# pod controls the cluster. Kafka Connect builds do not work, because they need
# an image builder that runs as root. No Kix package covers Kafka Connect,
# MirrorMaker 2, or the HTTP bridge yet.
#
# Moving to another release:
#   1. Read the release's CHANGELOG. An operator release drops old Kafka
#      versions, and kafka-cluster refuses a version it does not find here.
#   2. Set `release`, the digest of `image`, the versions and digests in
#      kafka-versions.nix (from kafka-versions.yaml upstream), and the bridge
#      image below.
#   3. Move the tag in crds/sources.txt and rbac/sources.txt, and run
#      `uv run scripts/vendor-crds.py strimzi-kafka-operator`.
#   4. Compare the Deployment and log4j2.properties with
#      packaging/install/cluster-operator/ upstream.
#   5. In kafka-cluster, compare the options in broker-config.nix with
#      KafkaClusterSpec.java upstream.
# A new operator release restarts every Kafka cluster, one node at a time,
# because the image of each Kafka version belongs to the release.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  # meta.version, the default image.tag, the start of each Kafka image's tag,
  # and the tag in crds/sources.txt and rbac/sources.txt.
  release = "1.4.0";

  name = scope.instanceName;
  ns = scope.namespaceName;

  readJSON = file: builtins.fromJSON (builtins.readFile file);

  kafkaVersions = import ./kafka-versions.nix;

  # Used only by a KafkaBridge that someone creates by hand.
  bridgeImage = "quay.io/strimzi/kafka-bridge:1.3.0@sha256:2376b622ff8300944a00ce1b4470810edb0534f42d7f34680f280dc9f08ea332";

  # The metrics Service, whose name the alerts select on.
  metricsServiceName = "${name}-metrics";
  httpPort = 8080;

  # The Lease that the vendored leader election role names.
  leaseName = "strimzi-cluster-operator";

  # The labels the operator puts on the pods of a Kafka
  # (operator-common/src/main/java/io/strimzi/operator/common/model/Labels.java
  # upstream).
  operandSelectors =
    let
      component = suffix: kafkaName: {
        "strimzi.io/cluster" = kafkaName;
        "strimzi.io/kind" = "Kafka";
        "strimzi.io/name" = "${kafkaName}-${suffix}";
      };
    in
    {
      kafka = component "kafka";
      brokers = kafkaName: component "kafka" kafkaName // { "strimzi.io/broker-role" = "true"; };
      pool = kafkaName: poolName: component "kafka" kafkaName // { "strimzi.io/pool-name" = poolName; };
      entityOperator = component "entity-operator";
      cruiseControl = component "cruise-control";
      extraMetrics = component "extra-metrics";
    };

  ready = {
    type = "Ready";
    status = "True";
  };
  # Return a readiness failure for a condition that stays until the spec
  # changes.
  refused = type: status: reason: {
    condition = { inherit type status reason; };
  };
  # What Kix waits for on a Kafka, and what it reports as failed.
  kafkaReadiness = {
    condition = ready;
    # The operator retries every two minutes, and these errors stay
    # until the spec changes. Timeouts and errors from Kafka can go
    # away by themselves, so they are not listed. A refused downgrade
    # is reported as a CompletionException, like many errors that go
    # away, so the deploy waits for it until its time is up.
    failed =
      map (refused "NotReady" "True") [
        "InvalidResourceException"
        "UnsupportedKafkaVersionException"
        "UnsupportedVersionException"
        "NoImageException"
      ]
      # The operator carries on after these two, and the Kafka stays
      # Ready with its old metadata version (KRaftMetadataManager.java
      # upstream) or its old volume size (PvcReconciler.java).
      ++ map (refused "Warning" "True") [
        "MetadataUpdateFailed"
        "PvcResizingWarning"
      ];
  };
in
{
  meta = {
    name = "strimzi-kafka-operator";
    version = release;
    description = "Strimzi cluster operator: runs Apache Kafka clusters declared as Kafka and KafkaNodePool resources";
    owner = "platform";
    defaultAliases = [ "strimziKafkaOperator" ];
    conflictsWith = [
      {
        key = "cluster:strimziKafkaOperator";
        reason = "each Strimzi operator watches every namespace, so two would reconcile the same Kafka clusters";
      }
    ];
    annotationDomains = [ "strimzi.io" ];
    k8s.supported = {
      minVersion = "1.32";
      maxVersion = "1.35";
      source = "Strimzi 1.4.0: its CHANGELOG supports Kubernetes 1.32 and newer, and its build tests 1.32 and 1.35 (.github/workflows/build.yml)";
    };
  };

  assertions =
    { config, ... }:
    [
      (kix.image.checkRelease {
        inherit (config) image;
        inherit release;
        reason = "the CRDs in kix/packages/experimental/strimzi-kafka-operator/crds, the ClusterRoles in its rbac directory, and the Kafka images in its kafka-versions.nix come from Strimzi ${release}";
        fix = "To update this package to another version, follow the instructions at the top of kix/packages/experimental/strimzi-kafka-operator/default.nix.";
      })
    ];

  options = {
    image = kix.options.image {
      repository = "quay.io/strimzi/operator";
      tag = release;
      digest = "sha256:e06a6319f408b919d357e3dda90c1d675171b984afae485c9c6688295c05e0d9";
      description = "Strimzi operator image. Its major.minor must be the package's release. The topic operator, the user operator, and the init container of Kafka pods run it too.";
    };

    kafkaRepository = lib.mkOption {
      type = lib.types.nonEmptyStr;
      default = "quay.io/strimzi/kafka";
      example = "registry.example.com/strimzi/kafka";
      description = "Repository of the Kafka images. The tag and digest of each Kafka version come from the package, so a mirror must hold the same images.";
    };

    # The values of upstream's Deployment.
    resources = kix.options.resources {
      requests = {
        cpu = "200m";
        memory = "384Mi";
      };
      limits = {
        cpu = "1";
        memory = "384Mi";
      };
    };

    metrics = kix.options.monitor;

    env = kix.options.env // {
      description = "Extra operator environment variables, such as STRIMZI_LOG_LEVEL or STRIMZI_FULL_RECONCILIATION_INTERVAL_MS. A value is a string, a `fieldRef` source, or a `secretKeyRef` source naming a Secret managed outside Kix with `kix.untrackedRef`. The variables the package sets or refuses fail with the reason.";
    };
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        prometheus ? null,
        ...
      }:
      let
        kafkaImage =
          version: "${config.kafkaRepository}:${release}-kafka-${version}@${kafkaVersions.${version}.digest}";
        newestKafkaImage = kafkaImage (lib.last (lib.naturalSort (builtins.attrNames kafkaVersions)));
        kafkaImageMap = lib.concatMapStrings (v: "${v}=${kafkaImage v}\n") (
          builtins.attrNames kafkaVersions
        );
        operatorImage = kix.image.ref config.image;

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            defaults = {
              # The intervals upstream's Deployment sets.
              STRIMZI_FULL_RECONCILIATION_INTERVAL_MS = "120000";
              STRIMZI_OPERATION_TIMEOUT_MS = "300000";
            };
            owned = [
              {
                vars.STRIMZI_NAMESPACE = "*";
                from = "this package, which has the operator watch every namespace";
                fix = "Remove it. The ClusterRoles are bound cluster-wide, and a cluster runs one Strimzi operator.";
              }
              {
                vars = {
                  STRIMZI_DEFAULT_TOPIC_OPERATOR_IMAGE = operatorImage;
                  STRIMZI_DEFAULT_USER_OPERATOR_IMAGE = operatorImage;
                  STRIMZI_DEFAULT_KAFKA_INIT_IMAGE = operatorImage;
                };
                from = "the image option";
                fix = "Set image instead.";
              }
              {
                vars = {
                  STRIMZI_KAFKA_IMAGES = kafkaImageMap;
                  STRIMZI_KAFKA_CONNECT_IMAGES = kafkaImageMap;
                  STRIMZI_KAFKA_MIRROR_MAKER_2_IMAGES = kafkaImageMap;
                  STRIMZI_DEFAULT_KAFKA_EXPORTER_IMAGE = newestKafkaImage;
                  STRIMZI_DEFAULT_EXTRA_METRICS_IMAGE = newestKafkaImage;
                  STRIMZI_DEFAULT_CRUISE_CONTROL_IMAGE = newestKafkaImage;
                };
                from = "this package, which pins the images of its Strimzi release";
                fix = "Remove it. To pull the Kafka images from a mirror, set kafkaRepository.";
              }
              {
                vars.STRIMZI_DEFAULT_KAFKA_BRIDGE_IMAGE = bridgeImage;
                from = "this package, which pins the images of its Strimzi release";
                fix = "Remove it. To run the HTTP bridge from another image, set spec.image of the KafkaBridge.";
              }
              {
                vars.STRIMZI_NETWORK_POLICY_GENERATION = "false";
                from = "this package, because Strimzi's own policies open the client listeners to every pod";
                fix = "Remove it. kafka-cluster writes the network policies.";
              }
              {
                vars.STRIMZI_POD_DISRUPTION_BUDGET_GENERATION = "true";
                from = "this package, because kafka-cluster relies on the PodDisruptionBudget the operator writes";
                fix = "Remove it.";
              }
              {
                vars.STRIMZI_POD_SECURITY_PROVIDER_CLASS = "restricted";
                from = "this package, so that Kafka pods meet the restricted Pod Security Standard";
                fix = "Remove it.";
              }
              {
                # Nothing Kix builds reads the PKCS #12 copies, and Strimzi 1.5
                # stops writing them by default.
                vars.STRIMZI_PKCS12_KEYSTORE_GENERATION = "false";
                from = "this package, which publishes certificates as PEM only";
                fix = "Remove it.";
              }
              {
                vars.KUBERNETES_SERVICE_DNS_DOMAIN = clusterConfig.clusterDomain;
                from = "clusterDomain in the cluster definition";
                fix = "Set clusterDomain instead.";
              }
              {
                vars = {
                  STRIMZI_LEADER_ELECTION_ENABLED = "true";
                  STRIMZI_LEADER_ELECTION_LEASE_NAME = leaseName;
                  STRIMZI_LEADER_ELECTION_LEASE_NAMESPACE.valueFrom.fieldRef.fieldPath = "metadata.namespace";
                  STRIMZI_LEADER_ELECTION_IDENTITY.valueFrom.fieldRef.fieldPath = "metadata.name";
                  STRIMZI_OPERATOR_NAMESPACE.valueFrom.fieldRef.fieldPath = "metadata.namespace";
                };
                from = "this package, whose operator replicas elect a leader in their own namespace";
                fix = "Remove it.";
              }
              {
                names = [ "STRIMZI_CUSTOM_RESOURCE_SELECTOR" ];
                reason = "the operator would ignore the Kafka resources that kafka-cluster creates.";
              }
              {
                names = [ "STRIMZI_POD_SET_RECONCILIATION_ONLY" ];
                reason = "the operator would no longer apply changes to Kafka resources.";
              }
            ];
          } config.env
        );

        subjects = [
          {
            kind = "ServiceAccount";
            name = self.serviceAccount.out.name;
            namespace = ns;
          }
        ];
        vendoredRules = role: (scope.rbac.vendored (./rbac + "/clusterrole-${role}.json")).rules;

        podLabels = scope.selectorLabels;

        probe = path: {
          httpGet = {
            inherit path;
            port = httpPort;
          };
          initialDelaySeconds = 10;
          periodSeconds = 30;
        };

        mkCRD =
          plural: args:
          scope.mkCRD (
            {
              spec = (readJSON (./crds + "/${plural}.kafka.strimzi.io.json")).spec;
              controller = self.deployment;
            }
            // args
          );
      in
      {
        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
        };

        clusterRoles = scope.rbac.mkClusterRoleSet scope {
          inherit subjects;
          roles = {
            "${name}-namespaced" = vendoredRules "strimzi-cluster-operator-namespaced";
            "${name}-global" = vendoredRules "strimzi-cluster-operator-global";
            "${name}-watched" = vendoredRules "strimzi-cluster-operator-watched";
          }
          # The operator binds these three to the pods it creates, by these
          # names, so it must hold their rules itself.
          // lib.genAttrs [
            "strimzi-kafka-broker"
            "strimzi-entity-operator"
            "strimzi-kafka-client"
          ] vendoredRules;
        };

        leaderElectionRole = scope.rbac.mkRoleSet scope {
          inherit subjects;
          roles."${name}-leader-election" = vendoredRules "strimzi-cluster-operator-leader-election";
        };

        crds = {
          kafkas = mkCRD "kafkas" {
            # Deleting a Kafka keeps the volume claims of node pools whose
            # deleteClaim is false. A new Kafka gets a new cluster ID, and its
            # nodes do not start on the old volumes, so every Kafka counts as
            # holding data.
            holdsData = true;
            readiness = kafkaReadiness;
            factBehavior = {
              endpoint = "terminate";
              podSelector = cr: operandSelectors.kafka cr.metadata.name;
            };
            # Count the helper pods with their containers, the bootstrap
            # Service, the headless Service, and Cruise Control's Service. The
            # node pools count the Kafka nodes.
            usesAtLeast =
              cr:
              let
                spec = cr.spec or { };
                podOf = parts: kix.usage.ofPod (map (p: { resources = p.resources or { }; }) parts);
                present = keys: from: map (k: from.${k}) (builtins.filter (k: from ? ${k}) keys);
                entityOperators = present [ "topicOperator" "userOperator" ] (spec.entityOperator or { });
              in
              kix.usage.add (
                [ { services = if spec ? cruiseControl then 3 else 2; } ]
                ++ lib.optional (entityOperators != [ ]) (podOf entityOperators)
                ++ map (part: podOf [ part ]) (present [ "cruiseControl" "extraMetrics" ] spec)
              );
          };
          kafkaNodePools = mkCRD "kafkanodepools" {
            holdsData = true;
            # Kafka cannot change the number of controllers of a running
            # cluster, while brokers can come and go. kafka-cluster writes the
            # number in this annotation of its controller pool only, so a change
            # counts as replacing a resource that holds data.
            replaceOnChange = [
              [
                "metadata"
                "annotations"
                "kafka-controller-quorum-size"
              ]
            ];
            # The operator writes the status of a pool while it reconciles the
            # Kafka of the pool, before it creates or restarts pods
            # (updateNodePoolStatuses in KafkaReconciler.java upstream). A pool
            # without a Kafka never gets one and counts as ready. kafka-cluster
            # sets a rule of its own on its pools.
            readiness = {
              path = "/status/clusterId";
              notEquals = "";
              # The operator keeps the old volumes and carries on when it cannot
              # make a storage change (KafkaPool.java upstream).
              failed = [ (refused "Warning" "True" "KafkaStorage") ];
            };
            # Count each node's container and its volume claims.
            usesAtLeast =
              cr:
              let
                spec = cr.spec or { };
                replicas = spec.replicas or 0;
                storage = spec.storage or { };
                volumes = if storage.type or null == "jbod" then storage.volumes or [ ] else [ storage ];
                claims = builtins.filter (v: v.type or null == "persistent-claim") volumes;
              in
              kix.usage.add (
                [
                  (kix.usage.times replicas (kix.usage.ofPod [ { resources = spec.resources or { }; } ]))
                ]
                ++ map (
                  v:
                  kix.usage.times replicas {
                    persistentvolumeclaims = 1;
                    "requests.storage" = v.size;
                  }
                ) claims
              );
          };
          kafkaTopics = mkCRD "kafkatopics" {
            # The topic operator deletes the topic and its messages with the
            # resource, unless the resource is unmanaged.
            holdsData = cr: (cr.metadata.annotations or { })."strimzi.io/managed" or "true" != "false";
            usesAtLeast = _: { };
            readiness = {
              condition = ready;
              # The topic operator refuses fewer partitions, another topic
              # name, and a second resource for one topic. Its other errors can
              # go away by themselves.
              failed = map (refused "Ready" "False") [
                "NotSupported"
                "ResourceConflict"
              ];
            };
          };
          kafkaUsers = mkCRD "kafkausers" {
            holdsData = false;
            usesAtLeast = _: { };
            # Every error has the reason ExecutionException, also one that goes
            # away, so no reason means that the user was refused.
            readiness.condition = ready;
          };
          kafkaRebalances = mkCRD "kafkarebalances" {
            holdsData = false;
            usesAtLeast = _: { };
            # No readiness: a rebalance waits for a person to approve it, and a
            # rebalance template never gets a status.
          };
          kafkaConnects = mkCRD "kafkaconnects" {
            holdsData = false;
            readiness.condition = ready;
          };
          kafkaConnectors = mkCRD "kafkaconnectors" {
            holdsData = false;
            usesAtLeast = _: { };
            readiness.condition = ready;
          };
          kafkaMirrorMaker2s = mkCRD "kafkamirrormaker2s" {
            holdsData = false;
            readiness.condition = ready;
          };
          kafkaBridges = mkCRD "kafkabridges" {
            holdsData = false;
            readiness.condition = ready;
          };
          # The operator's own record of the pods it runs.
          strimziPodSets = scope.mkCRD {
            spec = (readJSON ./crds/strimzipodsets.core.strimzi.io.json).spec;
            controller = self.deployment;
            holdsData = false;
          };
        };

        loggingConfig = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-logging";
          data."log4j2.properties" = builtins.readFile ./log4j2.properties;
        };

        metricsService =
          if config.metrics.enabled && prometheus != null then
            self.deployment
            |> kix.service.fromWorkload {
              name = metricsServiceName;
              labels."app.kubernetes.io/component" = "metrics";
              ports = [
                {
                  name = "metrics";
                  port = httpPort;
                  targetPort = "http";
                  protocol = "TCP";
                }
              ];
            }
            |> scope.mkResource
          else
            null;

        loggingMount = kix.mount.configMap self.loggingConfig {
          name = "logging";
          mountPath = "/opt/strimzi/custom-config";
          readOnly = true;
        };
        tmpMount = kix.mount.emptyDir {
          name = "tmp";
          mountPath = "/tmp";
          sizeLimit = "16Mi";
        };

        deployment =
          {
            inherit name;
            requires =
              builtins.attrValues self.crds
              ++ builtins.attrValues self.clusterRoles
              ++ builtins.attrValues self.leaderElectionRole;
            spec = {
              replicas = kix.availability.pick availability {
                none = 1;
                pod = 1;
                node = 2;
                zone = 2;
              };
              selector.matchLabels = podLabels;
              template = {
                metadata.labels = podLabels;
                spec = {
                  serviceAccount = self.serviceAccount;
                  enableServiceLinks = false;
                  terminationGracePeriodSeconds = 30;
                  securityContext = {
                    runAsNonRoot = true;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    (
                      {
                        name = "operator";
                        image = operatorImage;
                        args = [ "/opt/strimzi/bin/cluster_operator_run.sh" ];
                        inherit env;
                        ports = [ (kix.port "http" httpPort) ];
                        livenessProbe = probe "/healthy";
                        readinessProbe = probe "/ready";
                        resources = config.resources;
                        securityContext = {
                          allowPrivilegeEscalation = false;
                          capabilities.drop = [ "ALL" ];
                          readOnlyRootFilesystem = true;
                        };
                      }
                      // lib.optionalAttrs (config.image.pullPolicy != null) {
                        imagePullPolicy = config.image.pullPolicy;
                      }
                    )
                  ];
                };
              };
            };
          }
          |> kix.withMounts [
            self.loggingMount
            self.tmpMount
          ]
          |> scope.mkDeployment;

        root = {
          resource = self.deployment;
          requires = builtins.filter (r: r != null) [ self.metricsService ];
          out = {
            crds = {
              Kafka = self.crds.kafkas;
              KafkaNodePool = self.crds.kafkaNodePools;
              KafkaTopic = self.crds.kafkaTopics;
              KafkaUser = self.crds.kafkaUsers;
              KafkaRebalance = self.crds.kafkaRebalances;
              KafkaConnect = self.crds.kafkaConnects;
              KafkaConnector = self.crds.kafkaConnectors;
              KafkaMirrorMaker2 = self.crds.kafkaMirrorMaker2s;
              KafkaBridge = self.crds.kafkaBridges;
            };
            inherit operandSelectors kafkaReadiness;
            kafkaVersions = lib.mapAttrs (v: entry: {
              image = kafkaImage v;
              inherit (entry) metadataVersion;
            }) kafkaVersions;
            helperImage = newestKafkaImage;
            podSelector = self.deployment.out.selector;
            version = kix.image.version config.image;
          };
        };
      }
    )

    # DI passes a build function only the arguments its formals name, so
    # the wrapper names every argument kix.monitor reads.
    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      let
        sel = ''namespace="${ns}",service="${metricsServiceName}"'';
        operator = "Strimzi operator ${ns}/${name}";
        increase = metric: "sum by (namespace, service, kind) (increase(${metric}{${sel}}[30m]))";
        failed = increase "strimzi_reconciliations_failed_total";
        total = increase "strimzi_reconciliations_total";
        # Return the seconds until the CA certificates the operator reports
        # expire (KafkaAssemblyOperatorMetricsHolder.java upstream).
        caExpiry =
          matchers:
          "max by (namespace, service, resource_namespace, cluster, type) (strimzi_certificate_expiration_timestamp_ms{${sel}${matchers}}) / 1000 - time()";
      in
      kix.monitor {
        service = "metricsService";
        alerts = {
          StrimziOperatorDown = {
            expr = "sum by (namespace, service) (up{${sel}}) == 0 or absent(up{${sel}})";
            "for" = "10m";
            severity = "warning";
            summary = "The Strimzi Kafka operator is down.";
            description = "No replica of the ${operator} has answered a scrape for 10 minutes. Running Kafka clusters keep serving, but changes to Kafka resources are not applied, certificates are not renewed, and a Kafka pod that is deleted is not created again. Check the Deployment ${name} in namespace ${ns}.";
          };
          StrimziReconcileErrors = {
            expr = "${failed} / ${total} > 0.1 and ${failed} > 2.5";
            "for" = "15m";
            severity = "warning";
            summary = "The Strimzi Kafka operator fails to reconcile resources.";
            description = "The ${operator} has failed {{ $value | humanizePercentage }} of its reconciles of {{ $labels.kind }} resources over the last 30 minutes, so a Kafka cluster may not match its definition. Check the operator's log, and status.conditions of each resource (kubectl get kafka -A).";
          };
          StrimziReconcileStuck = {
            # The series is there only while a reconcile runs. Prometheus
            # renames the namespace label of the metric to exported_namespace.
            expr = "time() - min by (namespace, service, kind, exported_namespace, name) (strimzi_reconciliations_in_progress_start_time_seconds{${sel}}) > 3600";
            "for" = "5m";
            severity = "warning";
            summary = "The Strimzi Kafka operator has worked on one resource for over an hour.";
            description = "The ${operator} has been reconciling the {{ $labels.kind }} {{ $labels.exported_namespace }}/{{ $labels.name }} for {{ $value | humanizeDuration }}, and applies no other change to it until that ends. A restart of many brokers can take this long. Otherwise check the operator's log and the pods of the Kafka cluster.";
          };
          KafkaCertificateAuthorityExpiring = {
            expr = "${caExpiry '',type="cluster-ca"''} < 30 * 86400";
            "for" = "1h";
            severity = "warning";
            summary = "The cluster CA of a Kafka cluster expires within 30 days.";
            description = "The cluster CA certificate of the Kafka {{ $labels.resource_namespace }}/{{ $labels.cluster }} expires in {{ $value | humanizeDuration }}. The operator does not renew it. Issue a new certificate for the same key, put it in clusterCa.certificate of the kafka-cluster instance, and deploy.";
          };
          KafkaCertificateAuthorityExpiresSoon = {
            expr = "${caExpiry ""} < 7 * 86400";
            "for" = "15m";
            severity = "critical";
            summary = "A CA of a Kafka cluster expires within 7 days.";
            description = "The {{ $labels.type }} certificate of the Kafka {{ $labels.resource_namespace }}/{{ $labels.cluster }} expires in {{ $value | humanizeDuration }}. For cluster-ca, the brokers and their clients stop connecting when it does: renew clusterCa.certificate of the kafka-cluster instance now. The operator renews client-ca by itself, so for client-ca check the operator's log.";
          };
        };
      } args
    )
  ];
}
