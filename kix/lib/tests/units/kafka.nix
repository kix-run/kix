# Tests for the Kafka packages (strimzi-kafka-operator, kafka-cluster,
# kafka-topic, and kafka-user) and the kafka contract: each refusal beside a
# positive control, the rendered Kafka and node pools at availability none and
# zone, the CA Secrets and their generations, network policy, topics and users,
# the vendored sources' release, and the alert rules.

{
  lib,
  eval,
  kixlib,
  kixKeys,
  mkCluster,
  manifests,
  ofKind,
  byName,
  dataVersionsOf,
  evalFails,
  multiZone,
  singleNode,
  alertRulesOf,
  allSelect,
  prometheusStub,
  ...
}:

let
  operatorPackage = import ../../../packages/experimental/strimzi-kafka-operator;
  clusterPackage = import ../../../packages/experimental/kafka-cluster;
  topicPackage = import ../../../packages/experimental/kafka-topic;
  userPackage = import ../../../packages/experimental/kafka-user;
  ciliumPackage = import ../../../packages/experimental/cilium;
  secretPackage = import ../../../packages/stable/secret;
  secretRefPackage = import ../../../packages/stable/secret-ref;

  operatorFolder = ../../../packages/experimental/strimzi-kafka-operator;

  contract = kixlib.contracts.experimental.kafka;

  certificate = text: "-----BEGIN CERTIFICATE-----\n${text}\n-----END CERTIFICATE-----\n";
  required = {
    version = "4.4.0";
    metadataVersion = "4.4-IV2";
    clusterCa.certificate = certificate "b25l";
  };

  # A package with its options evaluated, for its assertions and warnings.
  # Build throws lose their message in tryEval, so those are checked with
  # evalFails.
  evaluated =
    {
      package,
      instanceName,
      namespaceName ? "data",
      config ? { },
      availability ? "none",
    }:
    let
      attrs = eval.callPackagePhase1 {
        inherit package availability;
        scope = { inherit instanceName namespaceName; };
      };
    in
    {
      inherit attrs;
      args = {
        config = eval.evaluateInstanceConfig {
          packageOptions = attrs.options;
          instCfg.config.imports = lib.toList config;
          inherit namespaceName instanceName;
        };
        deps = { };
      };
    };
  failedMessages =
    args:
    let
      e = evaluated args;
    in
    map (a: a.message) (builtins.filter (a: !a.assertion) (e.attrs.assertions e.args));
  says = fragment: messages: builtins.any (m: lib.hasInfix fragment m) messages;

  # The operator and a Kafka `events` in `data`. `caKey` is the secret instance
  # with the CA key. `modules` are added to the cluster.
  kafka =
    {
      operatorConfig ? { },
      config ? { },
      caKey ? {
        package = secretPackage;
        config = {
          source = ./kafka.nix;
          keys = [ "ca.key" ];
        };
      },
      caKeyName ? "events-ca-key",
      modules ? [ ],
    }:
    mkCluster (
      [
        {
          instances.strimzi-system.strimzi-kafka-operator = {
            package = operatorPackage;
            config = operatorConfig;
          };
          instances.data = {
            events = {
              package = clusterPackage;
              config = lib.mkMerge [
                required
                config
              ];
            };
            ${caKeyName} = caKey // {
              aliases = [ "clusterCaKey" ];
            };
          };
        }
      ]
      ++ modules
    );

  at = level: declared: lib.recursiveUpdate declared { cluster.availability.default = level; };
  zone = at "zone" multiZone;

  kafkaOf = args: byName "events" (ofKind "Kafka" (manifests (kafka args)));
  poolOf = pool: args: byName "events-${pool}" (ofKind "KafkaNodePool" (manifests (kafka args)));
  secretOf = name: args: byName name (ofKind "Secret" (manifests (kafka args)));

  topicIn =
    ns: name: config:
    { ref, ... }:
    {
      instances.${ns}.${name} = {
        package = topicPackage;
        deps.kafkaCluster = ref.data.events;
        inherit config;
      };
    };
  topicOf =
    clusterConfig: config:
    builtins.head (
      ofKind "KafkaTopic" (
        manifests (kafka {
          config = clusterConfig;
          modules = [ (topicIn "shop" "orders" ({ partitions = 3; } // config)) ];
        })
      )
    );

  # A login `name` in namespace `ns`. Without `sops`, the password is a
  # secret-ref with `keys`.
  userIn =
    {
      ns ? "shop",
      name ? "shop-kafka",
      config ? {
        topics.orders.access = [ "read" ];
      },
      sops ? true,
      keys ? [ "password" ],
      consumer ? false,
    }:
    { ref, ... }:
    {
      instances.${ns} = {
        ${name} = {
          package = userPackage;
          deps.kafkaCluster = ref.data.events;
          deps.password = ref.${ns}."${name}-password";
          inherit config;
        };
        "${name}-password" =
          if sops then
            {
              package = secretPackage;
              config = {
                source = ./kafka.nix;
                keys = [ "password" ];
              };
            }
          else
            {
              package = secretRefPackage;
              config = { inherit keys; };
            };
      }
      // lib.optionalAttrs consumer {
        orders = {
          package = topicPackage;
          deps.kafkaCluster = ref.data.events;
          config.partitions = 3;
        };
        probe.package = import ../../../../clusters/kafka-probe.nix;
      };
    };

  dependsOn = m: m.metadata.annotations.${kixKeys.dependsOn} or "";
  # The rendered manifests carry no identity annotation (the CLI adds it), so
  # the ordering tests read it from the part of the instance.
  hashOf =
    cluster: ns: instance: part:
    builtins.unsafeDiscardStringContext
      cluster.instances.${ns}.${instance}.raw.${part}.out.identityHash;
  readinessOf = m: builtins.fromJSON m.metadata.annotations.${kixKeys.readiness};
  withPrometheus.instances.monitoring.prometheus.package = prometheusStub;

  # Cilium as the enforcer, as the environment's CNI.
  cilium = {
    cluster.roles.cni = {
      binding = "shadowable";
      provider = "cilium (environment)";
    };
    networkPolicy.enable = true;
    instances.net.cilium.package = ciliumPackage;
    instances.net.platform-cilium.package = eval.mkImport {
      roles = [ "cni" ];
      out.helmChartConfig = null;
    };
  };

  # What a kix.mkImport stand-in for a Kafka elsewhere publishes.
  importOut = {
    bootstrapServers = [
      "broker-1.example.org:9096"
      "broker-2.example.org:9096"
    ];
    securityProtocol = "SASL_SSL";
    saslMechanism = "SCRAM-SHA-512";
    credentials.out = {
      keyRef = key: {
        secretKeyRef = {
          name = "shop-kafka";
          inherit key;
        };
      };
      keys = [
        "username"
        "password"
      ];
    };
  };
  depOf = out: {
    inherit out;
    _meta = {
      namespaceName = "shop";
      instanceName = "shop-kafka";
    };
  };
  # What the API server would refuse in `value`: a missing required field, a
  # field the schema does not have, a value of another type, or one outside an
  # enum.
  schemaFaults =
    path: schema: value:
    let
      properties = schema.properties or { };
      additional = schema.additionalProperties or null;
      type = schema.type or null;
      open = schema.x-kubernetes-preserve-unknown-fields or false;
      types = {
        object = builtins.isAttrs value;
        array = builtins.isList value;
        string = builtins.isString value;
        boolean = builtins.isBool value;
        integer = builtins.isInt value;
        number = builtins.isInt value || builtins.isFloat value;
      };
      wrongType =
        !(schema.x-kubernetes-int-or-string or false) && type != null && !(types.${type} or true);
    in
    if wrongType then
      [ "${path}: not of type ${type}" ]
    else if builtins.isAttrs value then
      map (field: "${path}.${field}: missing") (
        builtins.filter (field: !(value ? ${field})) (schema.required or [ ])
      )
      ++ lib.concatLists (
        lib.mapAttrsToList (
          field: fieldValue:
          if properties ? ${field} then
            schemaFaults "${path}.${field}" properties.${field} fieldValue
          else if builtins.isAttrs additional then
            schemaFaults "${path}.${field}" additional fieldValue
          else if open || additional == true || (properties == { } && type == "object") then
            [ ]
          else
            [ "${path}.${field}: unknown" ]
        ) value
      )
    else if builtins.isList value then
      lib.concatLists (
        lib.imap0 (
          i:
          schemaFaults "${path}[${toString i}]" (
            schema.items or { x-kubernetes-preserve-unknown-fields = true; }
          )
        ) value
      )
    else
      lib.optional (
        schema ? enum && !(builtins.elem value schema.enum)
      ) "${path}: ${builtins.toJSON value} is not one of ${builtins.toJSON schema.enum}";
  # The faults of every object of a Strimzi kind in `objects`.
  strimziFaults =
    objects:
    lib.concatMap (
      object:
      let
        crd = builtins.fromJSON (
          builtins.readFile (operatorFolder + "/crds/${lib.toLower object.kind}s.kafka.strimzi.io.json")
        );
        version = lib.last (lib.splitString "/" object.apiVersion);
        schema =
          (builtins.head (builtins.filter (v: v.name == version) crd.spec.versions)).schema.openAPIV3Schema;
      in
      schemaFaults object.kind schema.properties.spec object.spec
    ) (builtins.filter (o: lib.hasPrefix "kafka.strimzi.io/" (o.apiVersion or "")) objects);
  contractMessages =
    out: map (a: a.message) (builtins.filter (a: !a.assertion) (contract.assertions (depOf out)));
in
{
  # An operator image of another minor than the vendored definitions is
  # refused, and another patch of the release minor is not.
  kafka-operator-image-minor =
    let
      messages =
        tag:
        failedMessages {
          package = operatorPackage;
          instanceName = "strimzi-kafka-operator";
          config.image.tag = tag;
        };
      got = messages "1.3.0";
      fine = messages "1.4.1";
    in
    (says ''image.tag "1.3.0" is not a 1.4 release'' got && fine == [ ])
    || throw "strimzi-kafka-operator image refusal: ${builtins.toJSON { inherit got fine; }}";

  # Operator variables the package owns fail the build. Another passes.
  kafka-operator-env-refusals =
    let
      withEnv = env: kafka { operatorConfig = { inherit env; }; };
      accepted =
        builtins.filter
          (
            name:
            !evalFails (withEnv {
              ${name} = "x";
            })
          )
          [
            "STRIMZI_NAMESPACE"
            "STRIMZI_KAFKA_IMAGES"
            "STRIMZI_NETWORK_POLICY_GENERATION"
            "STRIMZI_POD_DISRUPTION_BUDGET_GENERATION"
            "STRIMZI_CUSTOM_RESOURCE_SELECTOR"
          ];
    in
    (
      accepted == [ ]
      && !evalFails (withEnv {
        STRIMZI_LOG_LEVEL = "DEBUG";
      })
    )
    || throw "strimzi-kafka-operator accepted: ${builtins.toJSON accepted}";

  # The vendored definitions and roles, and the tag of each Kafka image, come
  # from the package's release.
  kafka-operator-sources-match-release =
    let
      urls =
        file:
        builtins.filter (l: l != "" && !lib.hasPrefix "#" l) (
          map (l: builtins.head (lib.splitString " " (lib.trim l))) (
            lib.splitString "\n" (builtins.readFile file)
          )
        );
      release =
        (evaluated {
          package = operatorPackage;
          instanceName = "strimzi-kafka-operator";
        }).attrs.meta.version;
      all = urls (operatorFolder + "/crds/sources.txt") ++ urls (operatorFolder + "/rbac/sources.txt");
      stray = builtins.filter (u: !(lib.hasInfix "/${release}/" u)) all;
    in
    (builtins.length all == 17 && stray == [ ])
    || throw "sources.txt URLs not at ${release}: ${builtins.toJSON stray}";

  # The API server accepts every Kafka, node pool, topic, and user, with the
  # optional parts on and off.
  kafka-objects-match-schemas =
    let
      objects =
        modules: config:
        manifests (kafka {
          inherit config;
          modules = modules ++ [ (userIn { consumer = true; }) ];
        });
      off = objects [ (at "none" singleNode) ] {
        metrics.enabled = false;
        rebalancing.enabled = false;
      };
      on =
        objects
          [
            zone
            withPrometheus
          ]
          {
            maintenanceWindows = [ "* * 1-4 ? * SUN *" ];
            paused = true;
          };
      kinds = lib.unique (map (o: o.kind) (builtins.filter (o: strimziKind o) on));
      strimziKind = o: lib.hasPrefix "kafka.strimzi.io/" (o.apiVersion or "");
      faults = strimziFaults off ++ strimziFaults on;
      # The check itself reports a missing, an unknown, and a mistyped field.
      control = strimziFaults [
        {
          apiVersion = "kafka.strimzi.io/v1";
          kind = "Kafka";
          spec = {
            extraMetrics = { };
            entityOperator.nope = 1;
            cruiseControl = "on";
          };
        }
      ];
    in
    (
      faults == [ ]
      && builtins.length kinds == 4
      && builtins.all (fault: builtins.elem fault control) [
        "Kafka.extraMetrics.prometheusEndpoint: missing"
        "Kafka.entityOperator.nope: unknown"
        "Kafka.cruiseControl: not of type object"
      ]
    )
    || throw "Strimzi objects against their schemas: ${
      builtins.toJSON { inherit faults kinds control; }
    }";

  # At availability none: one controller and one broker, one copy, no rack, and
  # no Cruise Control. At zone: three of each, three copies with two in sync,
  # and one node of a pool in each zone.
  kafka-cluster-spec =
    let
      one = {
        modules = [ (at "none" singleNode) ];
      };
      three = {
        modules = [ zone ];
      };
      small = (kafkaOf one).spec;
      large = (kafkaOf three).spec;
      broker = (poolOf "broker" three).spec;
      volume = builtins.head broker.storage.volumes;
      spread = broker.template.pod.topologySpreadConstraints;
    in
    (
      (poolOf "broker" one).spec.replicas == 1
      && (poolOf "controller" one).spec.replicas == 1
      && !((poolOf "broker" one).spec.template.pod ? topologySpreadConstraints)
      && small.kafka.config."default.replication.factor" == 1
      && small.kafka.config."min.insync.replicas" == 1
      && !(small.kafka ? rack)
      && !(small ? cruiseControl)
      && broker.replicas == 3
      && broker.roles == [ "broker" ]
      && (poolOf "controller" three).spec.roles == [ "controller" ]
      && large.kafka.config."default.replication.factor" == 3
      && large.kafka.config."offsets.topic.replication.factor" == 3
      && large.kafka.config."transaction.state.log.min.isr" == 2
      && large.kafka.config."min.insync.replicas" == 2
      && large.kafka.config."auto.create.topics.enable" == false
      && large.kafka.rack.topologyKey == "topology.kubernetes.io/zone"
      &&
        map (a: a.mode) large.cruiseControl.autoRebalance == [
          "add-brokers"
          "remove-brokers"
        ]
      && volume.deleteClaim == false
      && volume.type == "persistent-claim"
      && builtins.length spread == 2
      && builtins.all (
        c: c.labelSelector.matchLabels."strimzi.io/pool-name" == "events-broker" && c.maxSkew == 1
      ) spread
    )
    || throw "kafka-cluster spec: ${builtins.toJSON { inherit small large broker; }}";

  # One listener, with TLS and a password, and permissions on every request.
  kafka-cluster-has-no-open-listener =
    let
      inherit ((kafkaOf { }).spec) kafka;
      listener = builtins.head kafka.listeners;
    in
    (
      builtins.length kafka.listeners == 1
      && listener.tls
      && listener.type == "internal"
      && listener.authentication.type == "scram-sha-512"
      && kafka.authorization == { type = "simple"; }
    )
    || throw "kafka-cluster listeners: ${builtins.toJSON kafka}";

  # More brokers than zones need `brokers.maxPerZone`. The limit stays when
  # brokers are removed, so the pods of the others do not change. Three brokers
  # or three controllers in two zones would leave one pending, so the build
  # fails.
  kafka-cluster-brokers-beyond-zones =
    let
      brokers =
        replicas: maxPerZone:
        (poolOf "broker" {
          config = {
            # The number of copies follows the number of brokers up to three.
            brokers = { inherit replicas maxPerZone; };
          };
          modules = [ zone ];
        }).spec.template.pod;
      zoneLimits =
        map
          (c: {
            inherit (c) maxSkew whenUnsatisfiable;
          })
          (
            builtins.filter (c: c.topologyKey == "topology.kubernetes.io/zone")
              (brokers 6 2).topologySpreadConstraints
          );
      twoZones =
        config:
        kafka {
          inherit config;
          modules = [
            (lib.recursiveUpdate zone {
              cluster.capabilities.availabilityZones = [
                "a"
                "b"
              ];
            })
          ];
        };
    in
    (
      zoneLimits == [
        {
          maxSkew = 2;
          whenUnsatisfiable = "DoNotSchedule";
        }
        {
          maxSkew = 1;
          whenUnsatisfiable = "ScheduleAnyway";
        }
      ]
      && brokers 4 2 == brokers 3 2
      && evalFails (kafka {
        config.brokers.replicas = 4;
        modules = [ zone ];
      })
      && evalFails (twoZones { })
      && evalFails (twoZones {
        brokers.replicas = 2;
        replicationFactor = 2;
        minInSyncReplicas = 1;
      })
      && evalFails (twoZones {
        brokers.maxPerZone = 2;
      })
    )
    || throw "kafka-cluster zones: ${builtins.toJSON zoneLimits}";

  # Without Cruise Control nothing empties a broker, so a refused removal fails
  # the deploy. With it, the same warning goes away by itself.
  kafka-cluster-refused-broker-removal-fails =
    let
      reasons =
        config:
        let
          inherit
            (readinessOf (kafkaOf {
              inherit config;
              modules = [ zone ];
            }))
            condition
            failed
            ;
        in
        [ condition.type ] ++ map (f: f.condition.reason) failed;
      without = reasons { rebalancing.enabled = false; };
      with' = reasons { };
    in
    (
      builtins.elem "ScaleDownPreventionCheck" without
      && builtins.elem "Ready" without
      && lib.remove "ScaleDownPreventionCheck" without == with'
    )
    || throw "Kafka readiness: ${builtins.toJSON { inherit without with'; }}";

  # A Kafka that keeps its old metadata version or its old volumes is Ready and
  # has a warning, so the warning alone fails the deploy.
  kafka-cluster-refused-change-fails =
    let
      inherit (readinessOf (kafkaOf { })) condition failed;
      reasons = map (f: "${f.condition.type}/${f.condition.reason}") failed;
    in
    (
      condition.type == "Ready"
      && builtins.elem "Warning/MetadataUpdateFailed" reasons
      && builtins.elem "Warning/KafkaStorage" reasons
      && builtins.elem "NotReady/InvalidResourceException" reasons
    )
    || throw "Kafka readiness: ${builtins.toJSON reasons}";

  # A changed number of controllers is a change to a fixed field of the
  # controller pool, and adding a broker changes no fixed field.
  kafka-cluster-controllers-are-fixed =
    let
      fixed = m: m.metadata.annotations.${kixKeys.fixedFields};
      pools = pool: map (config: poolOf pool { inherit config; });
      controllers = pools "controller" [
        { controllers.replicas = 3; }
        { controllers.replicas = 5; }
      ];
      brokers = pools "broker" [
        { brokers.replicas = 3; }
        { brokers.replicas = 4; }
      ];
      differ = ms: fixed (builtins.head ms) != fixed (lib.last ms);
    in
    (
      differ controllers
      && !differ brokers
      && (builtins.fromJSON (fixed (builtins.head controllers))).losesData
    )
    || throw "kafka-cluster fixed fields: ${builtins.toJSON (map fixed (controllers ++ brokers))}";

  # The Kafka comes after both pools. The operator writes the status of a pool
  # only after it saw the Kafka, so a pool is ready without one, and also with
  # the status of an earlier generation.
  kafka-cluster-pools-come-first =
    let
      cluster = kafka { };
      kafkaEdges = dependsOn (kafkaOf { });
      pools = map (role: poolOf role { }) [
        "controller"
        "broker"
      ];
      rules = map readinessOf pools;
    in
    (
      lib.hasInfix (hashOf cluster "data" "events" "controllers") kafkaEdges
      && lib.hasInfix (hashOf cluster "data" "events" "brokers") kafkaEdges
      && builtins.all (p: !lib.hasInfix (hashOf cluster "data" "events" "cluster") (dependsOn p)) pools
      && builtins.all (r: r.notEquals == "" && r.observedGeneration == false && !(r ? failed)) rules
    )
    || throw "kafka-cluster order: ${builtins.toJSON { inherit kafkaEdges rules; }}";

  # Each pool numbers its nodes in a range of its own, so a deleted cluster gets
  # its old numbers back, whatever brokers it gained or lost. More brokers than
  # the range has numbers fail the build.
  kafka-cluster-node-numbers =
    let
      ids =
        pool: config: (poolOf pool { inherit config; }).metadata.annotations."strimzi.io/next-node-ids";
      brokers = replicas: { brokers = { inherit replicas; }; };
    in
    (
      ids "controller" { } == "[0-9]"
      && ids "broker" { } == "[10-999]"
      && ids "broker" (brokers 7) == "[10-999]"
      && !evalFails (kafka {
        config = brokers 990;
      })
      && evalFails (kafka {
        config = brokers 991;
      })
    )
    || throw "kafka-cluster node numbers: ${ids "controller" { }} and ${ids "broker" { }}";

  # Assertions, one message each, and none for the required options.
  kafka-cluster-refusals =
    let
      messagesAt =
        availability: config:
        failedMessages {
          package = clusterPackage;
          instanceName = "events";
          inherit availability;
          config = [
            required
            config
          ];
        };
      messages = messagesAt "none";
      named =
        instanceName:
        failedMessages {
          package = clusterPackage;
          inherit instanceName;
          config = required;
        };
      got = {
        longName = named "abcdefghijklmnopqrstuvwxy";
        digit = named "7events";
        copies = messages { replicationFactor = 2; };
        inSync = messages { minInSyncReplicas = 2; };
        oneController = messagesAt "node" { controllers.replicas = 1; };
        oneBroker = messagesAt "pod" { brokers.replicas = 1; };
        allInSync = messagesAt "node" { minInSyncReplicas = 3; };
        twoBrokers = messagesAt "pod" { brokers.replicas = 2; };
        twoCopies = messagesAt "node" { replicationFactor = 2; };
        rebalancing = messages { rebalancing.enabled = true; };
        owned = messages { brokerConfig."min.insync.replicas" = 1; };
        reserved = messages { brokerConfig."ssl.keystore.location" = "/x"; };
        open = messages { brokerConfig."allow.everyone.if.no.acl.found" = true; };
        privateKey = messages {
          clusterCa.certificate = lib.mkForce "-----BEGIN PRIVATE KEY-----\nc2VjcmV0\n-----END PRIVATE KEY-----\n";
        };
        twoInOne = messages {
          clusterCa.additionalCertificates = [ (certificate "dHdv" + certificate "dGhyZWU=") ];
        };
      };
      expected = {
        longName = "leaves 24 characters";
        digit = "does not accept that name for a Service";
        copies = "replicationFactor is 2, and the cluster has 1";
        inSync = "minInSyncReplicas is 2, and each partition has only 1";
        oneController = "controllers.replicas is 1 at availability \"node\"";
        oneBroker = "writes must go on while one broker restarts";
        allInSync = "writes must go on while one broker restarts";
        twoBrokers = "confirm a write that only one broker has";
        twoCopies = "confirm a write that only one broker has";
        rebalancing = "the cluster has one broker";
        owned = "brokerConfig sets min.insync.replicas";
        reserved = "Strimzi writes these settings itself";
        open = "allow.everyone.if.no.acl.found";
        privateKey = "not one certificate in PEM text";
        twoInOne = "not one certificate in PEM text";
      };
      wrong = lib.filterAttrs (
        name: found: !(builtins.length found == 1 && says expected.${name} found)
      ) got;
      fine = {
        fits = named "abcdefghijklmnopqrstuvwx";
        defaults = map (level: messagesAt level { }) [
          "none"
          "pod"
          "node"
          "zone"
        ];
        twoBrokersByChoice = messagesAt "node" {
          brokers.replicas = 2;
          minInSyncReplicas = 1;
        };
        twoBrokersForTrials = messages { brokers.replicas = 2; };
        # Settings Strimzi accepts although it writes others with their prefix.
        allowed = messages {
          brokerConfig = {
            "ssl.cipher.suites" = "TLS_AES_256_GCM_SHA384";
            "log.retention.hours" = 24;
          };
        };
      };
      refused = lib.flatten (builtins.attrValues fine);
    in
    (
      wrong == { }
      && refused == [ ]
      # The text could be the private key, so no message repeats it.
      && !says "c2VjcmV0" got.privateKey
    )
    || throw "kafka-cluster refusals: ${builtins.toJSON { inherit wrong refused; }}";

  # Versions the operator does not run, a metadata version Kafka does not know,
  # and fields the package owns fail the build.
  kafka-cluster-build-refusals =
    let
      withConfig = config: kafka { inherit config; };
      accepted = builtins.attrNames (
        lib.filterAttrs (_: config: !evalFails (withConfig config)) {
          version = {
            version = lib.mkForce "4.2.0";
          };
          newMetadata.version = lib.mkForce "4.3.2";
          listeners.extraSpec.kafka.listeners = [ ];
          digest.extraSpec.kafka.template.clusterCaCert = { };
          authorization.extraSpec.kafka.authorization = null;
          image.extraSpec.kafka.image = "x";
          clusterCa.extraSpec.clusterCa.generateCertificateAuthority = true;
          rebalancing = {
            rebalancing.enabled = false;
            extraSpec.cruiseControl = { };
          };
          replicas.extraBrokerPool.replicas = 5;
          roles.extraControllerPool.roles = [ "broker" ];
          noMemoryHelper.metrics.resources = {
            requests.memory = lib.mkForce null;
            limits.memory = lib.mkForce null;
          };
          noMemory.brokers.resources = {
            requests.memory = lib.mkForce null;
            limits.memory = lib.mkForce null;
          };
        }
      );
      olderMetadata = kafkaOf { config.metadataVersion = lib.mkForce "4.3-IV0"; };
    in
    (
      accepted == [ ]
      && olderMetadata.spec.kafka.metadataVersion == "4.3-IV0"
      && !evalFails (withConfig {
        extraSpec.extraMetrics.groupExcludeRegex = "x";
      })
    )
    || throw "kafka-cluster accepted: ${builtins.toJSON accepted}";

  # An upgrade that is not finished warns, and so does a pause. A finished
  # upgrade does not.
  kafka-cluster-warnings =
    let
      rules =
        config:
        let
          e = evaluated {
            package = clusterPackage;
            instanceName = "events";
            config = required // config;
          };
        in
        map (w: w.rule) (e.attrs.warnings e.args);
      behind = rules { metadataVersion = "4.3-IV0"; };
      paused = rules { paused = true; };
    in
    (
      behind == [ "metadataVersionBehind" ]
      && paused == [ "paused" ]
      && rules { metadataVersion = "4.4-IV0"; } == [ ]
      && rules { } == [ ]
    )
    || throw "kafka-cluster warnings: ${builtins.toJSON { inherit behind paused; }}";

  # Strimzi takes the heap from the memory limit. Without one, the package sets
  # half of the request.
  kafka-cluster-heap =
    let
      withMemory =
        request: limit:
        (poolOf "broker" {
          config.brokers.resources = {
            requests.memory = request;
            limits.memory = lib.mkForce limit;
          };
        }).spec;
      limited = withMemory "2Gi" "2Gi";
      requested = withMemory "3Gi" null;
      large = withMemory "64Gi" null;
      helper = {
        requests.memory = "512Mi";
        limits.memory = lib.mkForce null;
      };
      helpers =
        (kafkaOf {
          config = {
            rebalancing.enabled = true;
            rebalancing.resources = helper;
            metrics.resources = helper;
            userOperator.resources = helper;
          };
        }).spec;
    in
    (
      !(limited ? jvmOptions)
      &&
        requested.jvmOptions == {
          "-Xms" = "1536m";
          "-Xmx" = "1536m";
        }
      && large.jvmOptions."-Xmx" == "5120m"
      && helpers.cruiseControl.jvmOptions."-Xmx" == "256m"
      && helpers.extraMetrics.jvmOptions."-Xmx" == "256m"
      && helpers.entityOperator.userOperator.jvmOptions."-Xmx" == "256m"
    )
    || throw "kafka-cluster heap: ${builtins.toJSON { inherit limited requested large; }}";

  # The operator finds the CA by two labels and follows its generations. A new
  # certificate changes both. A certificate that is only trusted changes the
  # certificate's one alone, so the operator does not issue new certificates.
  kafka-cluster-ca =
    let
      variant = config: {
        cert = secretOf "events-cluster-ca-cert" { inherit config; };
        key = secretOf "events-cluster-ca" { inherit config; };
      };
      generations = v: {
        cert = v.cert.metadata.annotations."strimzi.io/ca-cert-generation";
        key = v.key.metadata.annotations."strimzi.io/ca-key-generation";
      };
      first = variant { };
      trusting = variant { clusterCa.additionalCertificates = [ (certificate "dHdv") ]; };
      replaced = variant {
        clusterCa.certificate = lib.mkForce (certificate "dHdv");
        clusterCa.additionalCertificates = [ required.clusterCa.certificate ];
      };
      a = generations first;
      b = generations trusting;
      c = generations replaced;
      found =
        lib.all
          (
            s:
            s.metadata.labels."strimzi.io/cluster" == "events" && s.metadata.labels."strimzi.io/kind" == "Kafka"
          )
          [
            first.cert
            first.key
          ];
      plain = kafka { };
      spec = kafkaOf { };
      # Kix waits for the operator only when the Kafka's own spec changes.
      inputs =
        config: (kafkaOf { inherit config; }).spec.kafka.template.clusterCaCert.metadata.annotations;
      digests = map inputs [
        { }
        { clusterCa.additionalCertificates = [ (certificate "dHdv") ]; }
        { brokers.storage.size = "60Gi"; }
        { controllers.resources.limits.memory = "3Gi"; }
      ];
    in
    (
      found
      && builtins.length (lib.unique digests) == 4
      && builtins.match "[0-9]{1,9}" a.cert != null
      && a.cert != b.cert
      && a.key == b.key
      && b.cert != c.cert
      && b.key != c.key
      && first.cert.stringData."ca.crt" == required.clusterCa.certificate
      && trusting.cert.stringData."additional-1.crt" == certificate "dHdv"
      && !(first.key ? stringData)
      && spec.spec.clusterCa.generateCertificateAuthority == false
      && lib.hasInfix (hashOf plain "data" "events" "clusterCaPrivateKey") (dependsOn spec)
      && lib.hasInfix (hashOf plain "data" "events" "clusterCaCertificate") (dependsOn spec)
    )
    || throw "kafka-cluster CA: ${builtins.toJSON { inherit a b c; }}";

  # A paused Kafka waits for the condition that the operator writes for it.
  kafka-cluster-paused =
    let
      config.paused = true;
      cluster = kafkaOf { inherit config; };
      running = kafkaOf { };
    in
    (
      cluster.metadata.annotations."strimzi.io/pause-reconciliation" == "true"
      && (readinessOf cluster).condition.type == "ReconciliationPaused"
      # The operator never reports the generation of a paused Kafka.
      && (readinessOf cluster).observedGeneration == false
      && !(running.metadata.annotations ? "strimzi.io/pause-reconciliation")
    )
    || throw "kafka-cluster paused: ${builtins.toJSON cluster}";

  # The site mirrors the images the operator pulls: the one of this Kafka
  # version, and the newest one, which runs the helpers of every version.
  kafka-cluster-extra-images =
    let
      images = config: (kafka { inherit config; }).instances.data.events.raw.root.out.extraImages;
      older = images {
        version = lib.mkForce "4.3.2";
        metadataVersion = lib.mkForce "4.3-IV0";
      };
    in
    (
      builtins.length (images { }) == 1
      && builtins.length older == 2
      && lib.hasInfix "-kafka-4.3.2@" (builtins.head older)
      && lib.hasInfix "-kafka-4.4.0@" (lib.last older)
    )
    || throw "kafka-cluster extraImages: ${builtins.toJSON older}";

  # A CA key that Kix does not write must be the Secret the operator reads. One
  # that Kix writes from inline text lacks the operator's labels.
  kafka-cluster-ca-key-from-the-site =
    let
      withRef =
        caKeyName:
        kafka {
          inherit caKeyName;
          caKey = {
            package = secretRefPackage;
            config.keys = [ "ca.key" ];
          };
        };
      site = withRef "events-cluster-ca";
      inline = kafka {
        caKeyName = "events-cluster-ca";
        caKey = {
          package = secretPackage;
          config.stringData."ca.key" = "test";
        };
      };
    in
    (
      evalFails inline
      && evalFails (withRef "events-ca-key")
      && !evalFails site
      && byName "events-cluster-ca" (ofKind "Secret" (manifests site)) == null
    )
    || throw "kafka-cluster accepts a CA key Secret under another name, or refuses the right one";

  # Metrics follow `metrics.enabled` alone, so a Prometheus added later does not
  # change the Kafka. Each monitor names the ports by number.
  kafka-cluster-metrics =
    let
      without = kafkaOf { };
      all = manifests (kafka {
        modules = [ withPrometheus ];
      });
      ports = lib.listToAttrs (
        map (m: lib.nameValuePair m.metadata.name (map (e: e.portNumber) m.spec.podMetricsEndpoints)) (
          ofKind "PodMonitor" all
        )
      );
      off = (kafkaOf { config.metrics.enabled = false; }).spec;
    in
    (
      without.spec == (byName "events" (ofKind "Kafka" all)).spec
      && without.spec.kafka.metricsConfig.type == "strimziMetricsReporter"
      &&
        ports == {
          events-kafka = [ 9404 ];
          events-entity-operator = [
            8080
            8081
          ];
          events-extra-metrics = [ 9404 ];
        }
      && !(off.kafka ? metricsConfig)
      && !(off ? extraMetrics)
    )
    || throw "kafka-cluster metrics: ${builtins.toJSON ports}";

  # Each alert selects this Kafka's own series. The lag alert needs a threshold.
  kafka-cluster-alerts =
    let
      rulesWith =
        metrics:
        alertRulesOf "PrometheusRule" "events" (
          manifests (kafka {
            config = { inherit metrics; };
            modules = [ withPrometheus ];
          })
        );
      rules = rulesWith { };
      lag = rulesWith { maxConsumerLag = 500; };
    in
    (
      allSelect ''namespace="data"'' rules
      && !(rules ? KafkaConsumerLagHigh)
      && lib.hasSuffix "> 500" lag.KafkaConsumerLagHigh.expr
      && rulesWith { enabled = false; } == null
      && alertRulesOf "PrometheusRule" "events" (manifests (kafka { })) == null
    )
    || throw "kafka-cluster alerts: ${builtins.toJSON (builtins.attrNames rules)}";

  # Under Cilium: only the brokers' own peers reach the internal ports, nobody
  # reaches the client port without a login instance, and the operator's
  # namespace gets the other end of its rules.
  kafka-cluster-network-policy =
    let
      all = manifests (kafka {
        modules = [
          zone
          cilium
          (userIn { consumer = true; })
        ];
      });
      policies = ofKind "CiliumNetworkPolicy" all;
      policy = name: (byName name policies).spec;
      portsOf = rule: lib.concatMap (t: map (p: p.port) t.ports) (rule.toPorts or [ ]);
      from = rule: map (e: e.matchLabels."strimzi.io/name" or "operator") (rule.fromEndpoints or [ ]);
      ingress = map (r: {
        from = from r;
        ports = portsOf r;
      }) (policy "events-kafka").ingress;
      clients = builtins.filter (
        p:
        p.metadata.namespace == "data"
        && lib.any (r: builtins.elem "9093" (portsOf r)) (p.spec.ingress or [ ])
      ) policies;
      operatorEnd = policy "data-events-operator-egress";
    in
    (
      ingress == [
        {
          from = [ "events-kafka" ];
          ports = [
            "9090"
            "9091"
          ];
        }
        {
          from = [ "operator" ];
          ports = [
            "9090"
            "9091"
            "8443"
          ];
        }
        {
          from = [ "events-entity-operator" ];
          ports = [ "9091" ];
        }
        {
          from = [ "events-cruise-control" ];
          ports = [ "9091" ];
        }
        {
          from = [ "events-extra-metrics" ];
          ports = [ "9091" ];
        }
      ]
      && builtins.length clients == 1
      &&
        (builtins.head (builtins.head (builtins.head clients).spec.ingress).fromEndpoints)
        .matchLabels."app.kubernetes.io/instance" == "probe"
      && builtins.length operatorEnd.egress == 2
    )
    || throw "kafka-cluster network policy: ${
      builtins.toJSON {
        inherit ingress;
        clients = map (p: p.metadata.name) clients;
      }
    }";

  # A topic takes the cluster's copies, and a smaller number still takes writes
  # while one copy is down. It holds data unless it is unmanaged.
  kafka-topic-spec =
    let
      three.brokers.replicas = 3;
      topic = topicOf three { config."retention.ms" = 1000; };
      two = topicOf three { replicas = 2; };
      own = topicOf three { config."min.insync.replicas" = 1; };
      unmanaged = topicOf three { managed = false; };
      odd = topicOf three { name = "Orders_v1"; };
      long = topicOf three { name = lib.concatStrings (lib.replicate 249 "A"); };
      heartbeat = topicOf three { name = "__debezium-heartbeat.shop"; };
      holds = m: m.metadata.annotations.${kixKeys.holdsData};
    in
    (
      topic.metadata.name == "orders"
      && topic.metadata.namespace == "data"
      && topic.metadata.labels."strimzi.io/cluster" == "events"
      && topic.spec.replicas == 3
      &&
        topic.spec.config == {
          "min.insync.replicas" = 2;
          "retention.ms" = 1000;
        }
      && two.spec.config."min.insync.replicas" == 1
      && own.spec.config."min.insync.replicas" == 1
      && holds topic == "true"
      && holds unmanaged == "false"
      && unmanaged.metadata.annotations."strimzi.io/managed" == "false"
      && (readinessOf unmanaged).condition.type == "Unmanaged"
      && (readinessOf topic).condition.type == "Ready"
      && builtins.stringLength long.metadata.name <= 253
      && heartbeat.spec.topicName == "__debezium-heartbeat.shop"
      && odd.spec.topicName == "Orders_v1"
      && builtins.match "topic-orders-v1-[0-9a-f]{8}" odd.metadata.name != null
    )
    || throw "kafka-topic: ${
      builtins.toJSON {
        inherit
          topic
          two
          own
          unmanaged
          odd
          ;
      }
    }";

  # On three brokers, more copies than brokers, a write quorum above the copies, a name Kafka
  # keeps, and two instances for one topic fail the build.
  kafka-topic-refusals =
    let
      withTopics = modules: kafka { inherit modules; };
      one = topicIn "shop" "orders";
      reserved = failedMessages {
        package = topicPackage;
        instanceName = "orders";
        config = {
          name = "__consumer_offsets";
          partitions = 1;
        };
      };
      shared = {
        name = "events";
        partitions = 1;
      };
    in
    (
      says "Kafka keeps for itself" reserved
      && !evalFails (withTopics [ (one { partitions = 1; }) ])
      && evalFails (withTopics [
        (one {
          partitions = 1;
          replicas = 4;
        })
      ])
      && evalFails (withTopics [
        (one {
          partitions = 1;
          config."min.insync.replicas" = 4;
        })
      ])
      && evalFails (withTopics [
        (topicIn "shop" "a" shared)
        (topicIn "shop" "b" shared)
      ])
      # Instances of one name in two namespaces.
      && evalFails (withTopics [
        (topicIn "shop" "a" shared)
        (topicIn "web" "a" shared)
      ])
    )
    || throw "kafka-topic refusals: ${builtins.toJSON reserved}";

  # With a SOPS file the package writes both Secrets. The KafkaUser names the
  # one beside the Kafka, and the application waits for the KafkaUser.
  kafka-user-spec =
    let
      all = manifests cluster;
      cluster = kafka {
        modules = [
          (userIn {
            consumer = true;
            config = {
              topics.orders.access = [
                "read"
                "write"
              ];
              topics."shop-" = {
                access = [ "manage" ];
                match = "prefix";
              };
              consumerGroups.probe = { };
              transactionalIds.shop = { };
              quotas.producerByteRate = 1000;
            };
          })
        ];
      };
      user = builtins.head (ofKind "KafkaUser" all);
      password = user.spec.authentication.password.valueFrom.secretKeyRef;
      serverSecret = byName password.name (ofKind "Secret" all);
      credentials = byName "shop-kafka-credentials" (ofKind "Secret" all);
      acls = lib.listToAttrs (
        map (a: lib.nameValuePair "${a.resource.type}/${a.resource.name}" a) user.spec.authorization.acls
      );
      job = builtins.head (ofKind "Job" all);
    in
    (
      user.metadata.name == "shop.shop-kafka"
      && user.metadata.namespace == "data"
      && user.spec.authentication.type == "scram-sha-512"
      && serverSecret.metadata.namespace == "data"
      && password.key == "password"
      && password.name == "shop.shop-kafka-kafka-password"
      &&
        user.spec.template.secret.metadata.annotations."kafka-user-password-source"
        == builtins.hashFile "sha256" ./kafka.nix
      && credentials.metadata.namespace == "shop"
      && credentials.stringData.username == "shop.shop-kafka"
      && builtins.length user.spec.authorization.acls == 4
      &&
        acls."topic/orders".operations == [
          "Read"
          "Write"
        ]
      && acls."topic/shop-".resource.patternType == "prefix"
      && builtins.elem "Create" acls."topic/shop-".operations
      && !builtins.elem "Read" acls."topic/shop-".operations
      && acls."group/probe".operations == [ "Read" ]
      && acls."transactionalId/shop".operations == [ "Write" ]
      && user.spec.quotas == { producerByteRate = 1000; }
      && lib.hasInfix (hashOf cluster "shop" "shop-kafka" "user") (dependsOn job)
      && lib.hasInfix (hashOf cluster "shop" "shop-kafka" "serverPassword") (dependsOn user)
    )
    || throw "kafka-user: ${builtins.toJSON { inherit user acls; }}";

  # A user without permissions, or with all of them, two instances for one user,
  # a Kafka that Kix does not run, and a site's Secret without the username are
  # refused.
  kafka-user-refusals =
    let
      withUsers = modules: kafka { inherit modules; };
      messages =
        config:
        failedMessages {
          package = userPackage;
          instanceName = "shop-kafka";
          namespaceName = "shop";
          inherit config;
        };
      none = messages { };
      everything = messages { topics."*".access = [ "read" ]; };
      longName = failedMessages {
        package = userPackage;
        instanceName = lib.concatStrings (lib.replicate 40 "a");
        namespaceName = lib.concatStrings (lib.replicate 30 "b");
        config.topics.orders.access = [ "read" ];
      };
      shared = {
        user = "shop";
        topics.orders.access = [ "read" ];
      };
      site = withUsers [
        (userIn {
          sops = false;
          keys = [
            "username"
            "password"
          ];
        })
      ];
      siteUser = builtins.head (ofKind "KafkaUser" (manifests site));
      # Joined by a dash, the names of these two would be the same.
      siteSecret =
        ns: name:
        (builtins.head (
          ofKind "KafkaUser" (
            manifests (withUsers [
              (userIn {
                inherit ns name;
                sops = false;
                keys = [
                  "username"
                  "password"
                ];
              })
            ])
          )
        )).spec.authentication.password.valueFrom.secretKeyRef.name;
      imported = withUsers [
        (userIn { })
        { instances.data.events.package = lib.mkForce (eval.mkImport { out = importOut; }); }
        { instances.data.events.config = lib.mkForce { }; }
      ];
    in
    (
      says "no permissions" none
      && says "named \"*\"" everything
      && says "at most 63" longName
      && evalFails (withUsers [ (userIn { sops = false; }) ])
      && !evalFails site
      &&
        siteUser.spec.authentication.password.valueFrom.secretKeyRef.name
        == "shop.shop-kafka-kafka-password"
      && siteSecret "c" "a-b" != siteSecret "b-c" "a"
      && evalFails imported
      && evalFails (withUsers [
        (userIn {
          ns = "shop";
          config = shared;
        })
        (userIn {
          ns = "web";
          config = shared;
        })
      ])
      && !evalFails (withUsers [
        (userIn { ns = "shop"; })
        (userIn { ns = "web"; })
      ])
    )
    || throw "kafka-user refusals: ${builtins.toJSON { inherit none everything longName; }}";

  # A consumer accepts an import with a login, and one without a login on a
  # Kafka that asks for none. It refuses, by name, a server without a port, a
  # login that is missing, and a protocol Kafka does not know.
  kafka-contract =
    let
      noPort = contractMessages (importOut // { bootstrapServers = [ "broker-1.example.org" ]; });
      noLogin = contractMessages (
        removeAttrs importOut [
          "credentials"
          "saslMechanism"
        ]
      );
      wrongProtocol = contractMessages (importOut // { securityProtocol = "TLS"; });
      key = contractMessages (importOut // { caCertificate = "-----BEGIN PRIVATE KEY-----"; });
      open = contractMessages {
        bootstrapServers = [ "kafka.example.org:9092" ];
        securityProtocol = "PLAINTEXT";
      };
      checks =
        out:
        (builtins.tryEval (builtins.deepSeq (contract.check { fail = kixlib.fail; } out) true)).success;
    in
    (
      contractMessages importOut == [ ]
      && open == [ ]
      && says "bootstrapServers is not" noPort
      && says "credentials is missing" noLogin
      && says "saslMechanism is missing" noLogin
      && says "securityProtocol is not" wrongProtocol
      && says "caCertificate is not" key
      && !checks importOut
    )
    || throw "kafka contract: ${
      builtins.toJSON {
        inherit
          noPort
          noLogin
          wrongProtocol
          open
          ;
      }
    }";

  # A consumer gets the login when it knows the mechanism, null when clients do
  # not log in, and otherwise a build error that names both sides.
  kafka-contract-login =
    let
      login =
        mechanisms: out:
        contract.helpers.login {
          scope.fail = error: error;
          dep = depOf (importOut // out);
          inherit mechanisms;
        };
      scram = [ "SCRAM-SHA-512" ];
      known = login scram { };
      refused = login scram { saslMechanism = "PLAIN"; };
    in
    (
      known.mechanism == "SCRAM-SHA-512"
      && known.credentials.out.keys == importOut.credentials.out.keys
      && login scram { securityProtocol = "SSL"; } == null
      && refused.dependency == "kafka"
      && lib.hasInfix "logs in with PLAIN" refused.message
      && lib.hasInfix "supports only SCRAM-SHA-512" refused.message
    )
    || throw "kafka login: ${builtins.toJSON refused}";

  # The login line names the module of the mechanism, and is null without a
  # login.
  kafka-contract-jaas-config =
    let
      line =
        out:
        contract.helpers.jaasConfig {
          dep = depOf (importOut // out);
          usernameVar = "U";
          passwordVar = "P";
        };
    in
    (
      line { }
      == "org.apache.kafka.common.security.scram.ScramLoginModule required username=\"$(U)\" password=\"$(P)\";"
      && lib.hasPrefix "org.apache.kafka.common.security.plain.PlainLoginModule " (line {
        saslMechanism = "PLAIN";
      })
      && line { securityProtocol = "SSL"; } == null
    )
    || throw "kafka jaasConfig: ${builtins.toJSON (line { })}";

  # The Kafka carries its metadata version. A newer `version` alone can go back.
  kafka-data-version =
    let
      got =
        map
          (
            config:
            dataVersionsOf (
              manifests (kafka {
                inherit config;
              })
            )
          )
          [
            { }
            { metadataVersion = lib.mkForce "4.3-IV0"; }
          ];
    in
    got == [
      { "Kafka/events" = "4.4-IV2"; }
      { "Kafka/events" = "4.3-IV0"; }
    ]
    || throw "kafka-data-version: ${builtins.toJSON got}";
}
