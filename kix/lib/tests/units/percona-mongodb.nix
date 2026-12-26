# Tests for the MongoDB packages (percona-mongodb-operator,
# percona-mongodb-cluster, and percona-mongodb-database) and the mongodbDatabase
# contract: each refusal beside a positive control, the rendered
# PerconaServerMongoDB at availability none and zone, both store types, network
# policy, what a database hands to its consumer, two databases with one name in
# two namespaces, the vendored sources' release, and the alert rules.

{
  lib,
  eval,
  kixlib,
  kixKeys,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  dataVersionsOf,
  multiZone,
  singleNode,
  alertRulesOf,
  allSelect,
  prometheusStub,
  ...
}:

let
  operatorPackage = import ../../../packages/experimental/percona-mongodb-operator;
  clusterPackage = import ../../../packages/experimental/percona-mongodb-cluster;
  databasePackage = import ../../../packages/experimental/percona-mongodb-database;
  ciliumPackage = import ../../../packages/experimental/cilium;
  garagePackage = import ../../../packages/experimental/garage;
  secretPackage = import ../../../packages/stable/secret;
  secretRefPackage = import ../../../packages/stable/secret-ref;

  certManagerPackage = import ../../../packages/experimental/cert-manager;

  contract = kixlib.contracts.experimental.mongodbDatabase;

  # Stands in for a CA certificate. Nothing here reads past its first line.
  caCertificate = "-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----\n";

  # A package's failed assertion messages for `config`, evaluated against
  # its options. Build throws lose their message in tryEval, so those are
  # checked with evalFails.
  failedMessages =
    {
      package,
      instanceName,
      namespaceName ? "data",
      config ? { },
    }:
    let
      attrs = eval.callPackagePhase1 {
        inherit package;
        scope = { inherit instanceName namespaceName; };
      };
      evaluated = eval.evaluateInstanceConfig {
        packageOptions = attrs.options;
        instCfg.config.imports = [ config ];
        inherit namespaceName instanceName;
      };
    in
    map (a: a.message) (
      builtins.filter (a: !a.assertion) (
        attrs.assertions {
          config = evaluated;
          deps = { };
        }
      )
    );
  says = fragment: messages: builtins.any (m: lib.hasInfix fragment m) messages;

  systemUserKeys =
    lib.concatMap
      (role: [
        "MONGODB_${role}_USER"
        "MONGODB_${role}_PASSWORD"
      ])
      [
        "BACKUP"
        "CLUSTER_ADMIN"
        "CLUSTER_MONITOR"
        "DATABASE_ADMIN"
        "USER_ADMIN"
      ];

  # The operator and a replica set `mongodb` in `data` with its secrets.
  # `ca` overrides the name and the keys of the CA Secret. `modules` are added to the
  # cluster.
  perconaMongodb =
    {
      operatorConfig ? { },
      clusterConfig ? { },
      userKeys ? systemUserKeys,
      ca ? { },
      storeLogin ? false,
      modules ? [ ],
    }:
    let
      caSecret = {
        name = "mongodb-ca-cert";
        keys = [
          "ca.crt"
          "ca.key"
        ];
      }
      // ca;
    in
    mkCluster (
      [
        {
          instances.percona-mongodb-system.percona-mongodb-operator = {
            package = operatorPackage;
            config = operatorConfig;
          };
          instances.data = {
            mongodb = {
              package = clusterPackage;
              config = {
                inherit caCertificate;
              }
              // clusterConfig;
            };
            ${caSecret.name} = {
              package = secretPackage;
              aliases = [ "certificateAuthority" ];
              config.stringData = lib.genAttrs caSecret.keys (_: "test");
            };
            system-users = {
              package = secretPackage;
              aliases = [ "systemUsers" ];
              config.stringData = lib.genAttrs userKeys (_: "test");
            };
            encryption-key = {
              package = secretPackage;
              aliases = [ "encryptionKey" ];
              config.stringData.encryption-key = "test";
            };
            member-key = {
              package = secretPackage;
              aliases = [ "memberKey" ];
              config.stringData.mongodb-key = "test";
            };
          }
          // lib.optionalAttrs storeLogin {
            store-login = {
              package = secretPackage;
              aliases = [ "storageCredentials" ];
              config.stringData = {
                AWS_ACCESS_KEY_ID = "test";
                AWS_SECRET_ACCESS_KEY = "test";
              };
            };
          };
        }
      ]
      ++ modules
    );

  # A database `name` in namespace `ns` on `mongodb`. Without `sops`, the
  # password is a secret-ref with `keys`.
  databaseIn =
    {
      ns,
      name ? "app-db",
      config ? { },
      sops ? true,
      keys ? [ "password" ],
      consumer ? false,
    }:
    { ref, ... }:
    {
      instances.${ns} = {
        ${name} = {
          package = databasePackage;
          deps.mongodb = ref.data.mongodb;
          deps.password = ref.${ns}."${name}-password";
          inherit config;
        };
        "${name}-password" =
          if sops then
            {
              package = secretPackage;
              config = {
                source = ./percona-mongodb.nix;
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
        app.package = import ../../../../clusters/mongodb-probe.nix;
      };
    };

  clusterOf = all: byName "mongodb" (ofKind "PerconaServerMongoDB" all);
  specOf = args: (clusterOf (manifests (perconaMongodb args))).spec;
  dependsOn = m: m.metadata.annotations.${kixKeys.dependsOn} or "";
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

  externalStore = {
    destinationPath = "s3://backups/chat/";
    endpointUrl = "https://s3.example.org";
  };

  # What a kix.mkImport stand-in for a MongoDB elsewhere publishes.
  importOut = {
    hosts = [
      "db-0.example.org:27017"
      "db-1.example.org:27017"
    ];
    database = "chat";
    replicaSet = "rs0";
    credentials.out = {
      keyRef = key: {
        secretKeyRef = {
          name = "chat-db";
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
      namespaceName = "apps";
      instanceName = "chat-db";
    };
  };
  contractMessages =
    out: map (a: a.message) (builtins.filter (a: !a.assertion) (contract.assertions (depOf out)));
in
{
  # An operator image of another minor than the vendored definitions is
  # refused, and another patch of the release minor is not.
  percona-mongodb-operator-image-minor =
    let
      messages =
        tag:
        failedMessages {
          package = operatorPackage;
          instanceName = "percona-mongodb-operator";
          config.image.tag = tag;
        };
      got = messages "1.23.0";
      fine = messages "1.24.1";
    in
    (says ''image.tag "1.23.0" is not a 1.24 release'' got && fine == [ ])
    || throw "percona-mongodb-operator image refusal: ${builtins.toJSON { inherit got fine; }}";

  # Operator variables the package owns fail the build. Another passes.
  percona-mongodb-operator-env-refusals =
    let
      withEnv = env: perconaMongodb { operatorConfig = { inherit env; }; };
    in
    (
      evalFails (withEnv {
        WATCH_NAMESPACE = "data";
      })
      && evalFails (withEnv {
        DISABLE_TELEMETRY = "false";
      })
      && evalFails (withEnv {
        HOSTNAME = "other";
      })
      && !evalFails (withEnv {
        LOG_LEVEL = "DEBUG";
      })
    )
    || throw "percona-mongodb-operator env refusals: one did not fail, or the control failed";

  # The vendored definitions and roles come from the package's release.
  percona-mongodb-operator-sources-match-release =
    let
      urls =
        file:
        builtins.filter (l: l != "" && !lib.hasPrefix "#" l) (
          map (l: builtins.head (lib.splitString " " (lib.trim l))) (
            lib.splitString "\n" (builtins.readFile file)
          )
        );
      release =
        (operatorPackage {
          scope = {
            instanceName = "percona-mongodb-operator";
            namespaceName = "percona-mongodb-system";
          };
          inherit lib;
          kix = kixlib;
          availability = "none";
        }).meta.version;
      dir = ../../../packages/experimental/percona-mongodb-operator;
      stray = builtins.filter (u: !(lib.hasInfix "/v${release}/" u)) (
        urls (dir + "/crds/sources.txt") ++ urls (dir + "/rbac/sources.txt")
      );
    in
    stray == [ ] || throw "sources.txt URLs not at ${release}: ${builtins.toJSON stray}";

  # At availability none: one member, with the flag the operator asks for
  # below three, no placement, and backups off. At zone: three members spread
  # over zones, and no flag.
  percona-mongodb-cluster-spec =
    let
      one = specOf { modules = [ singleNode ]; };
      zone = specOf {
        modules = [ (lib.recursiveUpdate multiZone { cluster.availability.default = "zone"; }) ];
      };
      rs = spec: builtins.head spec.replsets;
      spread = (rs zone).topologySpreadConstraints;
    in
    (
      lib.hasPrefix "docker.io/percona/percona-server-mongodb:8.0.38-16@sha256:" one.image
      && one.crVersion == "1.24.0"
      && (rs one).size == 1
      && one.unsafeFlags.replsetSize
      && !((rs one) ? topologySpreadConstraints)
      && !one.backup.enabled
      && one.upgradeOptions.apply == "disabled"
      && one.secrets.users == "system-users"
      && one.secrets.encryptionKey == "encryption-key"
      && one.secrets.keyFile == "member-key"
      && (rs zone).size == 3
      && !(zone ? unsafeFlags)
      && builtins.any (c: c.topologyKey == "topology.kubernetes.io/zone") spread
      && builtins.all (
        c:
        c.labelSelector.matchLabels == {
          "app.kubernetes.io/name" = "percona-server-mongodb";
          "app.kubernetes.io/instance" = "mongodb";
          "app.kubernetes.io/replset" = "rs0";
          "app.kubernetes.io/component" = "mongod";
        }
      ) spread
    )
    || throw "PerconaServerMongoDB spec: ${builtins.toJSON { inherit one zone; }}";

  # The operator generates a system user it finds no key for, so each of the
  # ten keys is required.
  percona-mongodb-cluster-requires-every-system-user =
    let
      accepted = builtins.filter (
        key:
        !evalFails (perconaMongodb {
          userKeys = lib.remove key systemUserKeys;
        })
      ) systemUserKeys;
    in
    (accepted == [ ] && !evalFails (perconaMongodb { }))
    || throw "system users accepted without: ${builtins.toJSON accepted}";

  # Assertions, one message each, and none for the defaults or a schedule
  # name.
  percona-mongodb-cluster-refusals =
    let
      messages =
        config:
        failedMessages {
          package = clusterPackage;
          instanceName = "mongodb";
          config = {
            inherit caCertificate;
          }
          // config;
        };
      messagesFor =
        instanceName:
        failedMessages {
          package = clusterPackage;
          inherit instanceName;
          config = { inherit caCertificate; };
        };
      longName = messagesFor ("a" + lib.concatStrings (lib.replicate 47 "b"));
      fits = messagesFor ("a" + lib.concatStrings (lib.replicate 46 "b"));
      digit = messagesFor "7chat";
      noCertificate = messages { caCertificate = "./mongodb-ca.crt"; };
      withKey = messages {
        caCertificate = caCertificate + "-----BEGIN RSA PRIVATE KEY-----\n";
      };
      tag = messages { image.tag = "latest"; };
      sixFields = messages {
        backup = externalStore // {
          schedule = "0 0 2 * * *";
        };
      };
      named = messages {
        backup = externalStore // {
          schedule = "@weekly";
        };
      };
    in
    (
      says "leaves 47 characters" longName
      && fits == [ ]
      && builtins.length digit == 1
      && says "does not accept that name for a Service" digit
      && says "names no MongoDB version" tag
      && says "not five cron fields" sixFields
      && named == [ ]
      && says "not a certificate in PEM format" noCertificate
      && says "contains a private key" withKey
      && messages { } == [ ]
    )
    || throw "percona-mongodb-cluster refusals: ${
      builtins.toJSON {
        inherit
          longName
          fits
          digit
          tag
          sixFields
          named
          noCertificate
          withKey
          ;
      }
    }";

  # The agent sizes its work by the node's CPUs and not by its limits, so the
  # package bounds both. `backup.configuration` changes one option and keeps
  # the others, and without a memory limit there is nothing to derive.
  percona-mongodb-cluster-backup-agent-memory =
    let
      backupOf =
        backup:
        (specOf {
          storeLogin = true;
          clusterConfig.backup = externalStore // backup;
        }).backup;
      shipped = backupOf { };
      tuned = backupOf {
        configuration.backupOptions.numParallelCollections = 4;
        resources.limits.memory = "2Gi";
      };
      unlimited = backupOf { resources.limits.memory = lib.mkForce null; };
    in
    (
      shipped.hookScript.script == "export GOMEMLIMIT=858993459"
      && shipped.configuration.backupOptions.numParallelCollections == 1
      && shipped.configuration.restoreOptions.numParallelCollections == 1
      && tuned.hookScript.script == "export GOMEMLIMIT=1717986918"
      && tuned.configuration.backupOptions.numParallelCollections == 4
      && tuned.configuration.restoreOptions == shipped.configuration.restoreOptions
      && !(unlimited ? hookScript)
    )
    || throw "percona-mongodb-cluster backup agent memory: ${
      builtins.toJSON { inherit shipped tuned; }
    }";

  # Backup settings that contradict the dependencies, or that no store can
  # serve, fail the build.
  percona-mongodb-cluster-backup-refusals =
    let
      # Backups with `endpoint`, the root of the endpointService dependency.
      withStore =
        {
          endpoint ? null,
          backup ? { },
          modules ? [ ],
        }:
        perconaMongodb {
          storeLogin = true;
          clusterConfig.backup = {
            destinationPath = "s3://backups";
          }
          // backup;
          modules =
            modules
            ++ lib.optional (endpoint != null) (
              { ref, ... }:
              {
                instances.data.mongodb.deps.endpointService = ref.data.s3;
                instances.data.s3.package = endpoint;
              }
            );
        };
      # A store whose root is a Service that sends to `targetPort`.
      service =
        targetPort:
        { scope, ... }:
        {
          meta = {
            description = "An S3 store's Service";
            owner = "platform";
          };
          options = { };
          build =
            { self, ... }:
            {
              pods = scope.mkDeployment {
                name = "s3";
                spec = {
                  replicas = 1;
                  selector.matchLabels.app = "s3";
                  template.metadata.labels.app = "s3";
                  template.spec.containers = [
                    {
                      name = "s3";
                      image = "example.org/s3:1.0";
                      ports = [
                        {
                          name = "s3";
                          containerPort = 9000;
                        }
                      ];
                    }
                  ];
                };
              };
              root = self.service;
              service = scope.mkResource {
                apiVersion = "v1";
                kind = "Service";
                name = "s3";
                spec = {
                  selector = self.pods.out.selector;
                  ports = [
                    {
                      name = "s3";
                      port = 9000;
                      inherit targetPort;
                    }
                  ];
                };
              };
            };
        };
      # The same store, publishing `url` as its address.
      publishing =
        url:
        { scope, ... }@args:
        let
          package = service 9000 args;
        in
        package
        // {
          build =
            { self, ... }@buildArgs:
            package.build buildArgs
            // {
              root = {
                resource = self.service;
                out = { inherit url; };
              };
            };
        };
      inCluster = {
        endpoint = service 9000;
        modules = [ cilium ];
      };
    in
    (
      # A store login without backups, and backups without a login.
      evalFails (perconaMongodb {
        storeLogin = true;
      })
      # Two stores.
      && evalFails (withStore (inCluster // { backup.endpointUrl = "https://s3.example.org"; }))
      # A dependency that is no Service, and one whose port network policy
      # cannot use.
      && evalFails (withStore (inCluster // { endpoint = secretPackage; }))
      && evalFails (withStore (inCluster // { endpoint = service "s3"; }))
      && !evalFails (withStore inCluster)
      # A store that publishes an address without a scheme.
      && evalFails (withStore (inCluster // { endpoint = publishing "s3.data.svc.cluster.local:9000"; }))
      && !evalFails (
        withStore (inCluster // { endpoint = publishing "http://s3.data.svc.cluster.local:9000"; })
      )
      # An address with no usable port, and one inside the cluster while
      # egress is enforced.
      && evalFails (withStore {
        backup.endpointUrl = "https://s3.example.org:https";
      })
      && evalFails (withStore {
        backup.endpointUrl = "http://s3.storage.svc:9000";
        modules = [ cilium ];
      })
      && !evalFails (withStore {
        backup.endpointUrl = "http://s3.storage.svc:9000";
      })
      && evalFails (perconaMongodb {
        clusterConfig.backup = externalStore;
      })
      # A scheme for a store in the cluster that no dependency names.
      && evalFails (perconaMongodb {
        storeLogin = true;
        clusterConfig.backup = externalStore // {
          endpointScheme = "http";
        };
      })
      && evalFails (perconaMongodb {
        storeLogin = true;
        clusterConfig.backup = externalStore // {
          extraStorage.bucket = "other";
        };
      })
      # A schedule whose period cannot be derived needs maxBackupAge, once
      # the alert that uses it is rendered.
      && evalFails (perconaMongodb {
        storeLogin = true;
        clusterConfig.backup = externalStore // {
          schedule = "0 0 1 * *";
        };
        modules = [ withPrometheus ];
      })
      && !evalFails (perconaMongodb {
        storeLogin = true;
        clusterConfig = {
          backup = externalStore // {
            schedule = "0 0 1 * *";
          };
          metrics.maxBackupAge = "63d";
        };
        modules = [ withPrometheus ];
      })
      && !evalFails (perconaMongodb {
        storeLogin = true;
        clusterConfig.backup = externalStore;
      })
    )
    || throw "percona-mongodb-cluster backup refusals: one did not fail, or the control failed";

  # Another store than Amazon S3 gets the `minio` type with host:port, and
  # Amazon S3 the `s3` type with no endpoint.
  percona-mongodb-cluster-store-types =
    let
      storeOf =
        backup:
        (specOf {
          storeLogin = true;
          clusterConfig = { inherit backup; };
        }).backup.storages.main;
      other = storeOf externalStore;
      amazon = storeOf { destinationPath = "s3://backups"; };
    in
    (
      other == {
        type = "minio";
        minio = {
          bucket = "backups";
          prefix = "chat/data/mongodb";
          region = "us-east-1";
          credentialsSecret = "store-login";
          endpointUrl = "s3.example.org";
          secure = true;
        };
      }
      &&
        amazon == {
          type = "s3";
          s3 = {
            bucket = "backups";
            prefix = "data/mongodb";
            region = "us-east-1";
            credentialsSecret = "store-login";
          };
        }
    )
    || throw "stores: ${builtins.toJSON { inherit other amazon; }}";

  # Each replica set writes to a folder of its own, unless the definition
  # names one. Only with `keep` does deleting a backup delete its files, and
  # the task has another name then, because the operator applies a changed
  # `deleteFromStorage` only to a task with a new name.
  percona-mongodb-cluster-backup-tasks =
    let
      backupOf =
        backup:
        (specOf {
          storeLogin = true;
          clusterConfig.backup = externalStore // backup;
        }).backup;
      taskOf = backup: builtins.head (backupOf backup).tasks;
      all = taskOf { };
      three = taskOf {
        keep = 3;
        type = "physical";
        schedule = "@weekly";
      };
      named = (backupOf { folder = "data/old-name"; }).storages.main.minio.prefix;
    in
    (
      all == {
        name = "scheduled-logical-keep-all";
        enabled = true;
        schedule = "0 0 * * *";
        type = "logical";
        storageName = "main";
        retention = {
          type = "count";
          count = 0;
          deleteFromStorage = false;
        };
      }
      &&
        three == {
          name = "scheduled-physical";
          enabled = true;
          schedule = "@weekly";
          type = "physical";
          storageName = "main";
          retention = {
            type = "count";
            count = 3;
            deleteFromStorage = true;
          };
        }
      && named == "chat/data/old-name"
      && (backupOf { }).pitr.enabled
      && !(backupOf { pointInTimeRecovery = false; }).pitr.enabled
      && evalFails (perconaMongodb {
        storeLogin = true;
        clusterConfig.backup = externalStore // {
          folder = "/data";
        };
      })
    )
    || throw "backup tasks: ${builtins.toJSON { inherit all three named; }}";

  # The replica set carries the major.minor of the image tag, and its pods do
  # not.
  percona-mongodb-cluster-data-version =
    let
      got =
        map
          (
            tag:
            dataVersionsOf (
              manifests (perconaMongodb {
                clusterConfig.image = {
                  inherit tag;
                  digest = null;
                };
              })
            )
          )
          [
            "8.0.38-16"
            "7.0.18-11"
          ];
    in
    got == [
      { "PerconaServerMongoDB/mongodb" = "8.0"; }
      { "PerconaServerMongoDB/mongodb" = "7.0"; }
    ]
    || throw "percona-mongodb-cluster data versions: ${builtins.toJSON got}";

  # Garage publishes its S3 address as a finished URL, where a Service
  # publishes a function that builds one.
  percona-mongodb-cluster-garage-store =
    let
      storeOf =
        backup:
        (specOf {
          storeLogin = true;
          clusterConfig.backup = {
            destinationPath = "s3://backups";
            region = "garage";
          }
          // backup;
          modules = [
            cilium
            (
              { ref, ... }:
              {
                instances.data.mongodb.deps.endpointService = ref.storage.garage;
                instances.storage = {
                  garage.package = garagePackage;
                  garage-rpc = {
                    package = secretPackage;
                    aliases = [ "rpcSecret" ];
                    config.stringData.secret = "4c6f72656d20697073756d20646f6c6f722073697420616d65742c20636f6e73";
                  };
                  garage-admin = {
                    package = secretPackage;
                    aliases = [ "adminToken" ];
                    config.stringData.token = "test-token";
                  };
                };
              }
            )
          ];
        }).backup.storages.main.minio;
      asPublished = storeOf { };
      withTls = storeOf { endpointScheme = "https"; };
      address = "garage.storage.svc.cluster.local:3900";
    in
    (
      asPublished.endpointUrl == address
      && !asPublished.secure
      && withTls.endpointUrl == address
      && withTls.secure
    )
    || throw "garage store: ${builtins.toJSON { inherit asPublished withTls; }}";

  # The escape hatches refuse what the package derives and pass the rest.
  percona-mongodb-cluster-escape-hatches =
    let
      withReplset = extraReplset: perconaMongodb { clusterConfig = { inherit extraReplset; }; };
      withSpec = extraSpec: perconaMongodb { clusterConfig = { inherit extraSpec; }; };
      refuses =
        with': path: value:
        evalFails (with' (lib.setAttrByPath path value));
    in
    (
      refuses withReplset [ "name" ] "rs1"
      && refuses withReplset [ "resources" "limits" "memory" ] "4Gi"
      && refuses withReplset [ "volumeSpec" "emptyDir" ] { }
      && refuses withReplset [ "storage" "engine" ] "inMemory"
      && refuses withReplset [ "serviceAccountName" ] "other"
      && refuses withSpec [ "image" ] "example.org/mongodb:8.0"
      && refuses withSpec [ "initImage" ] "example.org/init:1.0"
      && refuses withSpec [ "replsets" ] [ ]
      && refuses withSpec [ "backup" "enabled" ] false
      && refuses withSpec [ "tls" "certManagementPolicy" ] "userProvided"
      && refuses withSpec [ "clusterServiceDNSSuffix" ] "svc.example.org"
      && refuses withSpec [ "clusterServiceDNSMode" ] "External"
      && refuses withSpec [ "unmanaged" ] true
      && refuses withSpec [ "pause" ] true
      && refuses withSpec [ "upgradeOptions" "apply" ] "recommended"
      && refuses withSpec [ "unsafeFlags" "replsetSize" ] true
      && !evalFails (withReplset {
        storage.wiredTiger.engineConfig.cacheSizeRatio = 0.4;
      })
      && evalFails (withReplset {
        size = 5;
      })
      && evalFails (withReplset {
        expose.enabled = true;
      })
      &&
        builtins.all
          (
            role:
            evalFails (withReplset {
              ${role}.enabled = true;
            })
          )
          [
            "arbiter"
            "nonvoting"
            "hidden"
          ]
      && evalFails (withSpec {
        search.enabled = true;
      })
      && evalFails (withSpec {
        crVersion = "1.23.0";
      })
      && evalFails (withSpec {
        sharding.enabled = true;
      })
      &&
        builtins.all
          (
            field:
            evalFails (withSpec {
              secrets.${field} = "other";
            })
          )
          [
            "users"
            "encryptionKey"
            "keyFile"
            "ssl"
            "sslInternal"
            "sslPBM"
          ]
      && evalFails (withSpec {
        allowUnsafeConfigurations = true;
      })
      && evalFails (withReplset {
        configuration = "operationProfiling:\n  mode: slowOp\n";
      })
      && !evalFails (withReplset {
        podDisruptionBudget.maxUnavailable = 0;
      })
      # mongosh needs the home directory the package sets. Other variables
      # are added to it.
      && evalFails (withReplset {
        env = [
          {
            name = "HOME";
            value = "/tmp";
          }
        ];
      })
      &&
        (builtins.head
          (clusterOf (
            manifests (withReplset {
              env = [
                {
                  name = "TZ";
                  value = "UTC";
                }
              ];
            })
          )).spec.replsets
        ).env == [
          {
            name = "HOME";
            value = "/";
          }
          {
            name = "TZ";
            value = "UTC";
          }
        ]
      && !evalFails (withSpec {
        updateStrategy = "RollingUpdate";
      })
    )
    || throw "percona-mongodb-cluster escape hatches: one did not fail, or a control failed";

  # `settings` is merged with the one field that lets a client without a
  # certificate connect, and cannot turn TLS or logins off.
  percona-mongodb-cluster-settings =
    let
      withSettings = settings: perconaMongodb { clusterConfig = { inherit settings; }; };
      refuses = path: value: evalFails (withSettings (lib.setAttrByPath path value));
      configurationOf =
        cluster:
        builtins.fromJSON (builtins.head (clusterOf (manifests cluster)).spec.replsets).configuration;
      tuned = configurationOf (withSettings {
        net.maxIncomingConnections = 500;
      });
    in
    (
      configurationOf (withSettings { }) == {
        net.tls.allowConnectionsWithoutCertificates = true;
      }
      &&
        tuned == {
          net = {
            maxIncomingConnections = 500;
            tls.allowConnectionsWithoutCertificates = true;
          };
        }
      && evalFails (withSettings {
        net.tls.mode = "disabled";
      })
      && evalFails (withSettings {
        net.tls.allowConnectionsWithoutCertificates = false;
      })
      && refuses [ "net" "port" ] 27018
      && refuses [ "replication" "replSetName" ] "rs1"
      && builtins.all (field: refuses [ "net" "tls" field ] "/tmp/other.pem") [
        "certificateKeyFile"
        "CAFile"
        "clusterFile"
        "clusterCAFile"
      ]
      && refuses [ "security" "authorization" ] "disabled"
      && refuses [ "security" "clusterAuthMode" ] "x509"
      && refuses [ "security" "keyFile" ] "/tmp/other"
      && refuses [ "security" "enableEncryption" ] false
      && refuses [ "security" "encryptionKeyFile" ] "/tmp/other"
      && refuses [ "security" "vault" ] { serverName = "vault.example.org"; }
      && refuses [ "security" "kmip" ] { serverName = "kmip.example.org"; }
      && refuses [ "security" "transitionToAuth" ] true
      && !evalFails (withSettings {
        security.javascriptEnabled = false;
      })
      # Other spellings of the same settings.
      && evalFails (withSettings {
        net.ssl.mode = "disabled";
      })
      && evalFails (withSettings {
        "net.tls.mode" = "disabled";
      })
      && evalFails (withSettings {
        net."tls.mode" = "disabled";
      })
      && !evalFails (withSettings {
        setParameter."a.parameter" = 1;
      })
    )
    || throw "percona-mongodb-cluster settings: ${builtins.toJSON tuned}";

  # Clients can rely on TLS: it is required, or accepted beside plain
  # connections, and never off.
  percona-mongodb-cluster-tls-mode =
    let
      withMode = mode: { clusterConfig.extraSpec.tls = { inherit mode; }; };
      shipped = (specOf { }).tls;
      preferred = (specOf (withMode "preferTLS")).tls;
    in
    (
      shipped == {
        mode = "requireTLS";
      }
      && preferred == { mode = "preferTLS"; }
      && evalFails (perconaMongodb (withMode "allowTLS"))
      && evalFails (perconaMongodb (withMode "disabled"))
    )
    || throw "percona-mongodb-cluster TLS mode: ${builtins.toJSON { inherit shipped preferred; }}";

  # The operator mounts each key as a volume named after its Secret, so one
  # Secret cannot hold both.
  percona-mongodb-cluster-member-key =
    let
      withKeys =
        keys:
        perconaMongodb {
          modules = [
            (
              { ref, ... }:
              {
                instances.data.mongodb.deps = {
                  encryptionKey = ref.data.both;
                  memberKey = ref.data.${keys};
                };
                instances.data.both = {
                  package = secretPackage;
                  config.stringData = {
                    encryption-key = "test";
                    mongodb-key = "test";
                  };
                };
              }
            )
          ];
        };
    in
    (evalFails (withKeys "both") && !evalFails (withKeys "member-key"))
    || throw "percona-mongodb-cluster member key: one Secret for both keys passed, or the control failed";

  # The operator finds the CA by the Secret's name. cert-manager takes any
  # name, reads other keys, and signs through an Issuer that the cluster waits
  # for.
  percona-mongodb-cluster-certificate-authority =
    let
      certManager.instances.cert-manager.cert-manager.package = certManagerPackage;
      tlsKeys = [
        "tls.crt"
        "tls.key"
      ];
      issuedCluster = perconaMongodb {
        ca = {
          name = "company-ca";
          keys = tlsKeys;
        };
        modules = [ certManager ];
      };
      issued = manifests issuedCluster;
      issuerHash = builtins.unsafeDiscardStringContext issuedCluster.instances.data.mongodb.raw.caIssuer.out.identityHash;
      issuer = byName "mongodb-ca" (ofKind "Issuer" issued);
      inherit (clusterOf issued) spec;
      signedCluster = perconaMongodb { modules = [ withPrometheus ]; };
      signed = manifests signedCluster;
      # Depends-on lists the hash in the store path of the Secret's marker.
      caHash = builtins.substring 11 32 (
        builtins.unsafeDiscardStringContext "${signedCluster.instances.data.mongodb.raw.caSecret}"
      );
      exporter = byName "mongodb-exporter" (ofKind "Deployment" signed);
      uris = builtins.filter (lib.hasPrefix "--mongodb.uri=") (builtins.head exporter.spec.template.spec.containers)
      .args;
    in
    (
      issuer.spec.ca.secretName == "company-ca"
      &&
        spec.tls.issuerConf == {
          name = "mongodb-ca";
          kind = "Issuer";
          group = "cert-manager.io";
        }
      && lib.hasInfix issuerHash (dependsOn (clusterOf issued))
      && ofKind "Issuer" signed == [ ]
      # Without this order, the operator could make a CA of its own.
      && lib.hasInfix "requires:${caHash}" (dependsOn (clusterOf signed))
      && uris != [ ]
      && builtins.all (lib.hasSuffix "/admin?tls=true&tlsCAFile=/etc/mongodb-ca/ca.crt") uris
      # The operator would not find this Secret, and cannot read these keys.
      && evalFails (perconaMongodb {
        ca.name = "company-ca";
      })
      && evalFails (perconaMongodb {
        ca.keys = tlsKeys;
      })
      # cert-manager cannot read these.
      && evalFails (perconaMongodb {
        modules = [ certManager ];
      })
      # A cert-manager without the Issuer definition.
      && evalFails (perconaMongodb {
        ca.keys = tlsKeys;
        modules = [
          {
            instances.cert-manager.cert-manager = {
              package = eval.mkImport { scope = "cluster"; };
              aliases = [ "certManager" ];
            };
          }
        ];
      })
      && evalFails (perconaMongodb {
        ca.keys = tlsKeys;
        clusterConfig.extraSpec.tls.issuerConf.name = "other";
        modules = [ certManager ];
      })
    )
    || throw "percona-mongodb-cluster certificate authority: ${
      builtins.toJSON {
        inherit issuer;
        inherit (spec) tls;
      }
    }";

  # Under an enforcer, MongoDB is open between the members and from the
  # operator's pods, the operator gets egress to it, and a store outside the
  # cluster opens its port for both.
  percona-mongodb-cluster-network-policy =
    let
      all = manifests (perconaMongodb {
        storeLogin = true;
        clusterConfig.backup = externalStore;
        modules = [ cilium ];
      });
      policy = name: (byName name (ofKind "CiliumNetworkPolicy" all)).spec;
      portsOf = rule: map (p: p.port) (builtins.head rule.toPorts).ports;
      ingress = (policy "mongodb-operand-ingress").ingress;
      egress = (policy "mongodb-operand-egress").egress;
      operatorEgress = (policy "data-mongodb-operator-egress").egress;
      toWorld443 = builtins.any (r: (r.toEntities or [ ]) == [ "world" ] && portsOf r == [ "443" ]);
    in
    (
      map portsOf ingress == [
        [ "27017" ]
        [ "27017" ]
      ]
      &&
        (builtins.elemAt ingress 1).fromEndpoints == [
          {
            matchLabels = {
              "app.kubernetes.io/instance" = "percona-mongodb-operator";
              "app.kubernetes.io/name" = "percona-mongodb-operator";
              "k8s:io.kubernetes.pod.namespace" = "percona-mongodb-system";
            };
          }
        ]
      && toWorld443 egress
      && toWorld443 operatorEgress
      && builtins.any (r: portsOf r == [ "27017" ]) operatorEgress
    )
    || throw "network policy: ${builtins.toJSON { inherit ingress egress operatorEgress; }}";

  # An imported operator is refused, because it has no definitions or pod
  # labels to read.
  percona-mongodb-cluster-operator-dependency =
    (
      evalFails (perconaMongodb {
        modules = [
          {
            instances.percona-mongodb-system.percona-mongodb-operator = {
              package = lib.mkForce (eval.mkImport { out.release = "1.24.0"; });
              aliases = [ "perconaMongodbOperator" ];
            };
          }
        ];
      })
      && !evalFails (perconaMongodb { })
    )
    || throw "percona-mongodb-cluster operator dependency: the import passed, or the control failed";

  # Custom placement that lets members share a node is refused at node.
  percona-mongodb-cluster-placement-refused =
    let
      atNode =
        clusterConfig:
        perconaMongodb {
          inherit clusterConfig;
          modules = [ (lib.recursiveUpdate multiZone { cluster.availability.default = "node"; }) ];
        };
    in
    (
      evalFails (atNode {
        extraReplset.topologySpreadConstraints = [ ];
      })
      && !evalFails (atNode { })
    )
    || throw "percona-mongodb-cluster placement: shared nodes passed, or the control failed";

  # The rules select the exporter's job, need a prometheus dependency and
  # metrics.enabled, and grow with the members and with backups.
  percona-mongodb-cluster-alerts =
    let
      rulesOf =
        {
          clusterConfig ? { },
          storeLogin ? false,
          modules ? [ withPrometheus ],
        }:
        alertRulesOf "PrometheusRule" "mongodb" (
          manifests (perconaMongodb {
            inherit clusterConfig modules storeLogin;
          })
        );
      one = rulesOf { clusterConfig.replicas = 1; };
      three = rulesOf { clusterConfig.replicas = 3; };
      backup = rulesOf {
        clusterConfig = {
          replicas = 1;
          backup = externalStore;
        };
        storeLogin = true;
      };
      noOplog = rulesOf {
        clusterConfig.backup = externalStore // {
          pointInTimeRecovery = false;
        };
        storeLogin = true;
      };
      # The alert looks no further back than the prometheus package keeps
      # data, and says so when the first backup may come later.
      weekly =
        (rulesOf {
          clusterConfig.backup = externalStore // {
            schedule = "@weekly";
          };
          storeLogin = true;
        }).MongoDBBackupNeverCompleted;
      mayBeLater = rule: lib.hasInfix "may not be due yet" rule.annotations.description;
      sel = ''namespace="data",job="mongodb-exporter"'';
    in
    (
      allSelect sel one
      && lib.hasInfix "offset 6d" weekly.expr
      && mayBeLater weekly
      && !mayBeLater backup.MongoDBBackupNeverCompleted
      && allSelect sel three
      && allSelect sel backup
      && one ? MongoDBDown
      && one ? MongoDBNoPrimary
      && !(one ? MongoDBMemberDown)
      && !(one ? MongoDBBackupMissing)
      && three ? MongoDBMemberDown
      && three ? MongoDBReplicationLagHigh
      && backup ? MongoDBBackupMissing
      && backup ? MongoDBOplogUploadStalled
      && !(noOplog ? MongoDBOplogUploadStalled)
      && rulesOf { modules = [ ]; } == null
      && rulesOf { clusterConfig.metrics.enabled = false; } == null
    )
    || throw "percona-mongodb-cluster alerts: one ${builtins.toJSON (builtins.attrNames one)}, three ${builtins.toJSON (builtins.attrNames three)}, backup ${builtins.toJSON (builtins.attrNames backup)}";

  # A database from a SOPS password: the application gets the login in its own
  # namespace, the Job sits beside the replica set, and the application is
  # ordered after the Job.
  percona-mongodb-database-consumer =
    let
      cluster = perconaMongodb {
        clusterConfig.replicas = 1;
        modules = [
          (databaseIn {
            ns = "apps";
            consumer = true;
          })
        ];
      };
      all = manifests cluster;
      credentials = byName "app-db-credentials" (ofKind "Secret" all);
      bootstrap = byName "app-db-apps-bootstrap" (ofKind "Job" all);
      jobHash = builtins.unsafeDiscardStringContext cluster.instances.apps.app-db.raw.bootstrapJob.out.identityHash;
      probe = byName "app-probe" (ofKind "Job" all);
      env = builtins.listToAttrs (
        map (e: lib.nameValuePair e.name e) (builtins.head probe.spec.template.spec.containers).env
      );
      roles =
        (lib.findFirst (e: e.name == "ROLES") null
          (builtins.head bootstrap.spec.template.spec.containers).env
        ).value;
      ca = byName "app-mongodb-ca" (ofKind "ConfigMap" all);
    in
    (
      credentials.metadata.namespace == "apps"
      && bootstrap.metadata.namespace == "data"
      &&
        env.MONGO_URL.value
        == "mongodb://$(MONGODB_USERNAME):$(MONGODB_PASSWORD)@mongodb-rs0-0.mongodb-rs0.data.svc.cluster.local:27017/apps_app-db?replicaSet=rs0&authSource=apps_app-db&tls=true&tlsCAFile=/etc/mongodb-ca/ca.crt"
      && ca.data."ca.crt" == caCertificate
      # The Job checks the members against it too.
      && builtins.any (c: c.data ? "bootstrap.js" && c.data."ca.crt" or null == caCertificate) (
        ofKind "ConfigMap" all
      )
      # The probe asks for both.
      &&
        builtins.fromJSON roles == [
          "readWrite"
          "dbAdmin"
        ]
      && env.MONGODB_PASSWORD.valueFrom.secretKeyRef.name == "app-db-credentials"
      && lib.hasInfix jobHash (dependsOn probe)
    )
    || throw "percona-mongodb-database consumer: ${
      builtins.toJSON {
        inherit env roles;
        dependsOn = dependsOn probe;
      }
    }";

  # Two instances of one name in two namespaces share a replica set without
  # sharing a database, a user, or an object beside the replica set.
  percona-mongodb-database-two-namespaces =
    let
      all = manifests (perconaMongodb {
        modules = [
          (databaseIn { ns = "apps"; })
          (databaseIn { ns = "web"; })
        ];
      });
      jobs = builtins.filter (j: j.metadata.namespace == "data") (ofKind "Job" all);
      databases = map (
        j:
        (lib.findFirst (e: e.name == "DATABASE") null (builtins.head j.spec.template.spec.containers).env)
        .value
      ) jobs;
    in
    (
      lib.sort lib.lessThan (map (j: j.metadata.name) jobs) == [
        "app-db-apps-bootstrap"
        "app-db-web-bootstrap"
      ]
      &&
        lib.sort lib.lessThan databases == [
          "apps_app-db"
          "web_app-db"
        ]
    )
    || throw "two databases: ${builtins.toJSON databases}";

  # Two instances never set the password of one user. `chat` in `team-a` and
  # `a-chat` in `team` get names of their own, and two instances that both
  # name one user of one database fail the build.
  percona-mongodb-database-shared-user =
    let
      two =
        first: second:
        perconaMongodb {
          modules = [
            (databaseIn {
              ns = "team-a";
              name = "chat";
              config = first;
            })
            (databaseIn {
              ns = "team";
              name = "a-chat";
              config = second;
            })
          ];
        };
      shared = {
        database = "chat";
        user = "chat";
      };
      databases = map (
        j:
        (lib.findFirst (e: e.name == "DATABASE") null (builtins.head j.spec.template.spec.containers).env)
        .value
      ) (ofKind "Job" (manifests (two { } { })));
    in
    (
      lib.sort lib.lessThan databases == [
        "team-a_chat"
        "team_a-chat"
      ]
      && evalFails (two shared shared)
      # Instances of one name, whose objects differ in nothing but the
      # namespace of the instance.
      && evalFails (perconaMongodb {
        modules =
          map
            (
              ns:
              databaseIn {
                inherit ns;
                config = shared;
              }
            )
            [
              "apps"
              "web"
            ];
      })
      # Two users of one database.
      && !evalFails (two shared (shared // { user = "reports"; }))
    )
    || throw "percona-mongodb-database shared user: ${builtins.toJSON databases}";

  # Without a SOPS file the package renders no Secret, so the site's Secret
  # must also hold the username. MongoDB's own databases, a user without a
  # role, a Job name Kubernetes refuses, and a server that is no
  # percona-mongodb-cluster are refused.
  percona-mongodb-database-refusals =
    let
      withDatabase = args: perconaMongodb { modules = [ (databaseIn ({ ns = "apps"; } // args)) ]; };
      reserved = failedMessages {
        package = databasePackage;
        instanceName = "app-db";
        config.database = "admin";
      };
      site = withDatabase {
        sops = false;
        keys = [
          "username"
          "password"
        ];
      };
      secretNames = map (s: s.metadata.name) (ofKind "Secret" (manifests site));
      longName = failedMessages {
        package = databasePackage;
        instanceName = "app-db";
        config.database = lib.concatStrings (lib.replicate 64 "a");
      };
      longJob = failedMessages {
        package = databasePackage;
        instanceName = "rocketchat-database-production";
        namespaceName = "a-namespace-with-a-rather-long-name";
      };
      imported = perconaMongodb {
        modules = [
          (databaseIn { ns = "apps"; })
          { instances.data.mongodb.package = lib.mkForce (eval.mkImport { out = importOut; }); }
        ];
      };
    in
    (
      says "MongoDB keeps for itself" reserved
      && says "database is" longName
      && builtins.length longName == 1
      && says "Kubernetes allows a Job at most 63" longJob
      && builtins.length longJob == 1
      && evalFails imported
      && evalFails (withDatabase {
        config.roles = [ ];
      })
      && evalFails (withDatabase {
        sops = false;
      })
      && !evalFails site
      && !builtins.elem "app-db-credentials" secretNames
      && !builtins.elem "app-db-apps-bootstrap-password" secretNames
    )
    || throw "percona-mongodb-database refusals: ${
      builtins.toJSON {
        inherit
          reserved
          longName
          longJob
          secretNames
          ;
      }
    }";

  # A consumer accepts an import with the required fields only, and refuses a
  # host without a port, or a missing field, by name.
  mongodb-database-contract =
    let
      withoutPort = contractMessages (importOut // { hosts = [ "db-0.example.org" ]; });
      noReplicaSet = contractMessages (removeAttrs importOut [ "replicaSet" ]);
      checks =
        out:
        (builtins.tryEval (builtins.deepSeq (contract.check { fail = kixlib.fail; } out) true)).success;
      unused = contractMessages (importOut // { inherit caCertificate; });
      refusedParameters =
        builtins.filter (parameters: contractMessages (importOut // { inherit parameters; }) == [ ])
          [
            { TLS = "false"; }
            { authSource = "admin"; }
            { retryWrites = false; }
            { appName = "a&tls=false"; }
          ];
    in
    (
      contractMessages importOut == [ ]
      &&
        contractMessages (
          importOut
          // {
            inherit caCertificate;
            tls = true;
            parameters.retryWrites = "false";
            roles = [ "readWrite" ];
          }
        ) == [ ]
      && says "caCertificate is set while tls is not true" unused
      && refusedParameters == [ ]
      && says "caCertificate is not" (
        contractMessages (
          importOut
          // {
            tls = true;
            caCertificate = "/etc/ssl/ca.crt";
          }
        )
      )
      && says "hosts is not" withoutPort
      && says "replicaSet is missing" noReplicaSet
      && !checks importOut
    )
    || throw "mongodbDatabase contract: ${
      builtins.toJSON {
        inherit
          withoutPort
          noReplicaSet
          unused
          refusedParameters
          ;
      }
    }";

  # A consumer's request for roles is checked against the roles an import
  # publishes. dbOwner covers the others, and an import that says nothing
  # about roles passes.
  mongodb-database-request-roles =
    let
      requested = contract.helpers.requestRoles [
        "readWrite"
        "dbAdmin"
      ];
      messagesFor =
        out:
        map (a: a.message) (
          builtins.filter (a: !a.assertion) (requested.assertions (depOf (importOut // out)))
        );
      lacking = messagesFor { roles = [ "readWrite" ]; };
      reader = contract.helpers.requestRoles [ "read" ];
    in
    (
      builtins.all (a: a.assertion) (
        reader.assertions (depOf (importOut // { roles = [ "readWrite" ]; }))
      )
      # A value of the wrong type gets the contract's message.
      &&
        builtins.length (messagesFor {
          roles = null;
        }) == 1
      &&
        builtins.length (messagesFor {
          roles = "readWrite";
        }) == 1
      &&
        builtins.length (messagesFor {
          tls = "true";
          inherit caCertificate;
        }) >= 1
      && builtins.length lacking == 1
      && says "lacks dbAdmin" lacking
      && messagesFor { } == [ ]
      && messagesFor { roles = [ "dbOwner" ]; } == [ ]
      && says "hosts is not" (messagesFor {
        hosts = [ "db-0.example.org" ];
      })
    )
    || throw "mongodbDatabase roles: ${builtins.toJSON lacking}";

  # The connection string names every member, takes the database as authSource
  # when the import gives none, and adds TLS, the CA file, and the import's own
  # parameters only when they are set.
  mongodb-database-connection-string =
    let
      url =
        out:
        contract.helpers.connectionString {
          dep = depOf (importOut // out);
          usernameVar = "U";
          passwordVar = "P";
        };
      hosts = "db-0.example.org:27017,db-1.example.org:27017";
      plain = url { };
      tls = url {
        tls = true;
        authSource = "admin";
      };
      hosted = url {
        tls = true;
        inherit caCertificate;
        parameters.retryWrites = "false";
      };
    in
    (
      plain == "mongodb://$(U):$(P)@${hosts}/chat?replicaSet=rs0&authSource=chat"
      && tls == "mongodb://$(U):$(P)@${hosts}/chat?replicaSet=rs0&authSource=admin&tls=true"
      &&
        hosted
        == "mongodb://$(U):$(P)@${hosts}/chat?replicaSet=rs0&authSource=chat&tls=true&tlsCAFile=/etc/mongodb-ca/ca.crt&retryWrites=false"
    )
    || throw "connection strings: ${builtins.toJSON { inherit plain tls hosted; }}";
}
