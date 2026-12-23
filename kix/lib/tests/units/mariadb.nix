# Tests for the MariaDB packages (mariadb-operator, mariadb-cluster, and
# mariadb-database) and the mysqlDatabase contract: each refusal beside a
# positive control, the rendered MariaDB at availability none and zone, backups
# and restore, network policy, what a database hands to its consumer, databases
# of one name in two namespaces, the vendored sources' release, and the alert
# rules.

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
  operatorPackage = import ../../../packages/experimental/mariadb-operator;
  clusterPackage = import ../../../packages/experimental/mariadb-cluster;
  databasePackage = import ../../../packages/experimental/mariadb-database;
  ciliumPackage = import ../../../packages/experimental/cilium;
  secretPackage = import ../../../packages/stable/secret;
  secretRefPackage = import ../../../packages/stable/secret-ref;

  contract = kixlib.contracts.experimental.mysqlDatabase;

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

  # The operator and a MariaDB `mariadb` in `data` with its passwords. `bucket`
  # is the `out` of an s3Bucket import, and `restoreBucket` that of another.
  mariadb =
    {
      config ? { },
      passwordKeys ? [
        "root-password"
        "replication-password"
        "metrics-password"
      ],
      bucket ? null,
      restoreBucket ? null,
      modules ? [ ],
    }:
    mkCluster (
      [
        (
          { ref, ... }:
          {
            instances.mariadb-system.mariadb-operator.package = operatorPackage;
            instances.data = {
              mariadb = {
                package = clusterPackage;
                inherit config;
                deps =
                  lib.optionalAttrs (bucket != null) { s3Bucket = ref.data.bucket; }
                  // lib.optionalAttrs (restoreBucket != null) { restoreBucket = ref.data.old-bucket; };
              };
              system-passwords = {
                package = secretPackage;
                aliases = [ "systemPasswords" ];
                config.stringData = lib.genAttrs passwordKeys (_: "test");
              };
            }
            // lib.optionalAttrs (bucket != null) {
              bucket.package = eval.mkImport { out = bucketOut // bucket; };
            }
            // lib.optionalAttrs (restoreBucket != null) {
              old-bucket.package = eval.mkImport { out = bucketOut // restoreBucket; };
            };
          }
        )
      ]
      ++ modules
    );

  # What a kix.mkImport stand-in for a bucket elsewhere publishes.
  bucketOut = {
    url = "https://s3.example.org";
    bucket = "backups";
    region = "eu-west-1";
    credentials.out = {
      name = "bucket-key";
      keyRef = key: {
        secretKeyRef = {
          name = "bucket-key";
          inherit key;
        };
      };
      keys = [
        "accessKeyId"
        "secretAccessKey"
      ];
    };
  };

  # A database `name` in namespace `ns` on `mariadb`. Without `sops`, the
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
          deps.mariadb = ref.data.mariadb;
          deps.password = ref.${ns}."${name}-password";
          inherit config;
        };
        "${name}-password" =
          if sops then
            {
              package = secretPackage;
              config = {
                source = ./mariadb.nix;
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
        app.package = import ../../../../clusters/mysql-probe.nix { };
      };
    };

  mariadbOf = all: byName "mariadb" (ofKind "MariaDB" all);
  specOf = args: (mariadbOf (manifests (mariadb args))).spec;
  dependsOn = m: m.metadata.annotations.${kixKeys.dependsOn} or "";
  withPrometheus.instances.monitoring.prometheus.package = prometheusStub;
  atZone = lib.recursiveUpdate multiZone { cluster.availability.default = "zone"; };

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

  # What a kix.mkImport stand-in for a server elsewhere publishes.
  importOut = {
    host = "db.example.org";
    port = "3306";
    database = "shop";
    server = "mysql";
    version = "8.4";
    credentials.out = {
      keyRef = key: {
        secretKeyRef = {
          name = "shop-db";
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
      instanceName = "shop-db";
    };
  };
  # The messages for a consumer that supports `servers`.
  acceptMessages =
    servers: out:
    map (a: a.message) (
      builtins.filter (a: !a.assertion) ((contract.helpers.accept servers).assertions (depOf out))
    );
in
{
  # An operator image of another release than the vendored definitions is
  # refused.
  mariadb-operator-image-release =
    let
      messages =
        tag:
        failedMessages {
          package = operatorPackage;
          instanceName = "mariadb-operator";
          config.image.tag = tag;
        };
      got = messages "25.8.4";
      fine = messages "26.10.2";
    in
    (says "25.8.4" got && fine == [ ])
    || throw "mariadb-operator image refusal: ${builtins.toJSON { inherit got fine; }}";

  # The vendored definitions and roles come from the package's release.
  mariadb-operator-sources-match-release =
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
            instanceName = "mariadb-operator";
            namespaceName = "mariadb-system";
          };
          inherit lib;
          kix = kixlib;
          availability = "none";
        }).meta.version;
      dir = ../../../packages/experimental/mariadb-operator;
      stray = builtins.filter (u: !(lib.hasInfix "/${release}/" u)) (
        urls (dir + "/crds/sources.txt") ++ urls (dir + "/rbac/sources.txt")
      );
    in
    stray == [ ] || throw "sources.txt URLs not at ${release}: ${builtins.toJSON stray}";

  # The operator's defaults and checks need its webhook, so every custom
  # resource is applied after the Job that proves the webhook answers.
  mariadb-operator-crd-handles-gated =
    let
      cluster = mariadb {
        bucket = { };
        config.replicas = 3;
        modules = [
          withPrometheus
          (databaseIn { ns = "apps"; })
        ];
      };
      checkHash = builtins.unsafeDiscardStringContext cluster.instances.mariadb-system.mariadb-operator.raw.webhookCheck.out.identityHash;
      resources = builtins.filter (m: lib.hasPrefix "k8s.mariadb.com/" m.apiVersion) (manifests cluster);
      kinds = lib.unique (map (m: m.kind) resources);
      ungated = builtins.filter (m: !(lib.hasInfix checkHash (dependsOn m))) resources;
    in
    (builtins.length kinds == 6 && ungated == [ ])
    || throw "ungated: ${
      builtins.toJSON (map (m: "${m.kind}/${m.metadata.name}") ungated)
    }, kinds ${builtins.toJSON kinds}";

  # The policy compares the replication switch before and after an update, and
  # its binding denies.
  mariadb-operator-topology-policy =
    let
      all = manifests (mariadb { });
      policy = (byName "mariadb-operator-topology" (ofKind "ValidatingAdmissionPolicy" all)).spec;
      binding = (byName "mariadb-operator-topology" (ofKind "ValidatingAdmissionPolicyBinding" all)).spec;
      rule = builtins.head policy.matchConstraints.resourceRules;
    in
    (
      rule.operations == [ "UPDATE" ]
      && rule.resources == [ "mariadbs" ]
      && lib.hasInfix "oldObject.spec.?replication.?enabled" (builtins.head policy.validations).expression
      && policy.failurePolicy == "Fail"
      && binding.policyName == "mariadb-operator-topology"
      && binding.validationActions == [ "Deny" ]
    )
    || throw "topology policy: ${builtins.toJSON { inherit policy binding; }}";

  # The policy on volume claims reads the claims of the data volumes, looks at
  # creation only, and lets every first deploy pass. The webhook check runs
  # after it, so it proves that the API server can read the claims.
  mariadb-operator-existing-data-policy =
    let
      cluster = mariadb { };
      all = manifests cluster;
      policy = (byName "mariadb-operator-existing-data" (ofKind "ValidatingAdmissionPolicy" all)).spec;
      bindingObject = byName "mariadb-operator-existing-data" (
        ofKind "ValidatingAdmissionPolicyBinding" all
      );
      binding = bindingObject.spec;
      rule = builtins.head policy.matchConstraints.resourceRules;
      raw = cluster.instances.mariadb-system.mariadb-operator.raw;
      bindingHash = builtins.unsafeDiscardStringContext raw.existingDataPolicyBinding.out.identityHash;
      check = byName raw.webhookCheck.out.name (ofKind "Job" all);
    in
    (
      rule.operations == [ "CREATE" ]
      && policy.paramKind.kind == "PersistentVolumeClaim"
      && binding.paramRef.parameterNotFoundAction == "Allow"
      && binding.paramRef.selector.matchLabels == { "pvc.k8s.mariadb.com/role" = "storage"; }
      && binding.validationActions == [ "Deny" ]
      && lib.hasInfix bindingHash (dependsOn check)
    )
    || throw "existing data policy: ${builtins.toJSON { inherit policy binding; }}";

  # Two controllers from availability pod up, so that a failover does not need
  # the node that was lost.
  mariadb-operator-replicas =
    let
      controllers =
        level:
        (byName "mariadb-operator" (
          ofKind "Deployment" (
            manifests (mariadb {
              modules = [
                (if level == "none" then singleNode else { cluster.availability.default = level; })
              ];
            })
          )
        )).spec.replicas;
    in
    (controllers "none" == 1 && controllers "pod" == 2)
    || throw "mariadb-operator replicas: none ${toString (controllers "none")}, pod ${toString (controllers "pod")}";

  # At availability none: one server, no replication, and no placement. At
  # zone: three servers over three zones, semi-synchronous, with the operator
  # left to choose the primary.
  mariadb-cluster-spec =
    let
      one = specOf { modules = [ singleNode ]; };
      oneWithBackups = specOf {
        modules = [ singleNode ];
        bucket = { };
      };
      zone = specOf { modules = [ atZone ]; };
      spread = zone.topologySpreadConstraints;
      repl = zone.replication;
    in
    (
      lib.hasPrefix "docker.io/library/mariadb:12.3.4@sha256:" one.image
      && one.replicas == 1
      && !(one ? replication)
      && !(one ? topologySpreadConstraints)
      && !(one ? podDisruptionBudget)
      &&
        one.rootPasswordSecretKeyRef == {
          name = "system-passwords";
          key = "root-password";
        }
      && one.updateStrategy.mariadbAutoUpgradeEnabled
      && zone.replicas == 3
      && repl.enabled
      && repl.semiSyncEnabled
      && repl.semiSyncWaitPoint == "AfterSync"
      && repl.semiSyncBootAsReplica
      && repl.syncBinlog == 1
      # Without both, a replica loses rows with no error after a failover.
      && repl.gtidStrictMode
      && lib.hasInfix "log_slave_updates=ON" zone.myCnf
      # Half of it must be longer than Kubernetes takes to notice a lost node.
      && lib.hasInfix "slave_net_timeout=120" zone.myCnf
      && !(lib.hasInfix "log_slave_updates" one.myCnf)
      # Without its own binary log, no replicas can start from its backup.
      && lib.hasInfix "log_bin=mariadb-bin" oneWithBackups.myCnf
      && !(lib.hasInfix "log_bin" one.myCnf)
      && !(lib.hasInfix "log_bin" zone.myCnf)
      && repl.primary == { autoFailover = true; }
      && !(repl.replica ? recovery)
      && zone.podDisruptionBudget == { maxUnavailable = 1; }
      && builtins.any (c: c.topologyKey == "topology.kubernetes.io/zone") spread
      && builtins.all (
        c:
        c.labelSelector.matchLabels == {
          "app.kubernetes.io/name" = "mariadb";
          "app.kubernetes.io/instance" = "mariadb";
        }
      ) spread
      # The Jobs that restore a backup get only the affinity.
      && builtins.any (
        t: t.topologyKey == "topology.kubernetes.io/zone"
      ) zone.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution
      && !(one ? affinity)
    )
    || throw "MariaDB spec: ${builtins.toJSON { inherit one zone; }}";

  # The operator generates a password it finds no key for, so the package
  # requires each key it uses, and no other.
  mariadb-cluster-requires-passwords =
    let
      withKeys =
        replicas: passwordKeys:
        mariadb {
          inherit passwordKeys;
          config.replicas = replicas;
        };
    in
    (
      evalFails (withKeys 1 [ "metrics-password" ])
      && !evalFails (withKeys 1 [ "root-password" ])
      && evalFails (withKeys 3 [ "root-password" ])
      && !evalFails (
        withKeys 3 [
          "root-password"
          "replication-password"
        ]
      )
      && evalFails (mariadb {
        config.replicas = 1;
        passwordKeys = [ "root-password" ];
        modules = [ withPrometheus ];
      })
    )
    || throw "mariadb-cluster passwords: a missing key passed, or a control failed";

  # Each bad option is refused with its own message, and the defaults are not.
  mariadb-cluster-option-refusals =
    let
      messages =
        config:
        failedMessages {
          package = clusterPackage;
          instanceName = "mariadb";
          inherit config;
        };
      longName = failedMessages {
        package = clusterPackage;
        instanceName = lib.concatStrings (lib.replicate 40 "a");
      };
      got = {
        fine = messages { };
        settings = messages { settings.log-bin = "other"; };
        prefixed = messages { settings.loose_rpl_semi_sync_master_enabled = false; };
        otherSetting = messages { settings.max_connections = 500; };
        schedule = messages { backup.schedule = "@daily"; };
        tag = messages { image.tag = "lts"; };
        single = messages {
          replicas = 1;
          backup.pointInTimeRecovery = true;
        };
        inherit longName;
      };
    in
    (
      got.fine == [ ]
      && got.otherSetting == [ ]
      && says "settings sets log-bin" got.settings
      && says "settings sets loose_rpl_semi_sync_master_enabled" got.prefixed
      && says "not five cron fields" got.schedule
      && says "names no MariaDB version" got.tag
      && says "backup.pointInTimeRecovery is true and replicas is 1" got.single
      && says "is 40 characters" got.longName
    )
    || throw "mariadb-cluster option refusals: ${builtins.toJSON got}";

  # A MariaDB version the operator has no startup script for is refused.
  mariadb-cluster-server-version =
    let
      withTag =
        tag:
        mariadb {
          config.image = {
            inherit tag;
            digest = null;
          };
        };
    in
    (evalFails (withTag "10.5.29") && !evalFails (withTag "11.8.3"))
    || throw "mariadb-cluster server version: 10.5 passed, or 11.8 failed";

  # MariaDB 10.6 cannot replay archived binary logs, so archiving them there is
  # refused. Backups alone are accepted.
  mariadb-cluster-binary-log-version =
    let
      with106 =
        backup:
        mariadb {
          bucket = { };
          config = {
            inherit backup;
            replicas = 3;
            image = {
              tag = "10.6.24";
              digest = null;
            };
          };
        };
    in
    (
      evalFails (with106 { })
      && !evalFails (with106 {
        pointInTimeRecovery = false;
      })
    )
    || throw "mariadb-cluster binary logs: 10.6 with archiving passed, or without it failed";

  # extraSpec cannot take over what the package owns, such as the primary the
  # operator chooses. Another field passes.
  mariadb-cluster-extra-spec =
    let
      withSpec = extraSpec: mariadb { config = { inherit extraSpec; }; };
    in
    (
      builtins.all (extraSpec: evalFails (withSpec extraSpec)) [
        { replication.primary.podIndex = 1; }
        { galera.enabled = true; }
        { storage.pvcRetentionPolicy.whenDeleted = "Delete"; }
        { rootEmptyPassword = true; }
      ]
      && !evalFails (withSpec {
        timeZone = "UTC";
      })
    )
    || throw "mariadb-cluster extraSpec: an owned field passed, or the control failed";

  # Custom placement that lets servers share a node is refused at zone.
  mariadb-cluster-placement-refused =
    let
      withSpec =
        extraSpec:
        mariadb {
          config = { inherit extraSpec; };
          modules = [ atZone ];
        };
    in
    (
      evalFails (withSpec {
        topologySpreadConstraints = [ ];
        affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [ ];
      })
      && !evalFails (withSpec { })
    )
    || throw "mariadb-cluster placement: shared nodes passed, or the control failed";

  # With a bucket, one server gets scheduled backups. Several also get archived
  # binary logs and a backup to fill replicas from, each under its own prefix.
  mariadb-cluster-backups =
    let
      objects =
        config:
        let
          all = manifests (mariadb {
            inherit config;
            bucket = { };
          });
          prefixes =
            kind:
            lib.mapAttrs (_: o: o.spec.storage.s3.prefix) (
              lib.listToAttrs (map (o: lib.nameValuePair o.metadata.name o) (ofKind kind all))
            );
        in
        {
          inherit (mariadbOf all) spec;
          backups = prefixes "PhysicalBackup";
          archives = prefixes "PointInTimeRecovery";
          readiness = map (o: builtins.fromJSON o.metadata.annotations.${kixKeys.readiness}) (
            ofKind "PhysicalBackup" all
          );
          s3 = (byName "mariadb-backup" (ofKind "PhysicalBackup" all)).spec.storage.s3;
        };
      one = objects { replicas = 1; };
      three = objects { replicas = 3; };
      noArchive = objects {
        replicas = 3;
        backup.pointInTimeRecovery = false;
      };
    in
    (
      one.backups == {
        mariadb-backup = "data/mariadb/backups";
      }
      && one.archives == { }
      && !(one.spec ? pointInTimeRecoveryRef)
      && one.s3.endpoint == "s3.example.org"
      && one.s3.tls.enabled
      &&
        three.backups == {
          mariadb-backup = "data/mariadb/backups";
          mariadb-replica-seed = "data/mariadb/replicas";
        }
      && three.archives == { mariadb-binlogs = "data/mariadb/binlogs"; }
      && three.spec.pointInTimeRecoveryRef.name == "mariadb-binlogs"
      && three.spec.replication.replica.recovery.enabled
      &&
        three.spec.replication.replica.bootstrapFrom.physicalBackupTemplateRef.name
        == "mariadb-replica-seed"
      && noArchive.archives == { }
      # The MariaDB waits for the replica seed, whose suspended schedule never
      # reports Complete=True.
      && builtins.all (rule: rule.path or null == "/spec/mariaDbRef/name") three.readiness
      && builtins.length three.readiness == 2
    )
    || throw "mariadb-cluster backups: ${
      builtins.toJSON {
        inherit (one) backups archives s3;
        three = { inherit (three) backups archives; };
      }
    }";

  # A bucket that deletes objects before the retention ends, or whose key
  # cannot write, is refused.
  mariadb-cluster-bucket-refusals =
    let
      with' = bucket: mariadb { inherit bucket; };
    in
    (
      evalFails (with' {
        expireAfterDays = 7;
      })
      && !evalFails (with' {
        expireAfterDays = 30;
      })
      && evalFails (with' {
        permissions = {
          read = true;
          write = false;
        };
      })
      && !evalFails (with' { })
    )
    || throw "mariadb-cluster bucket: a bad bucket passed, or a control failed";

  # A restore reads the old prefix and writes under its own. Without a bucket,
  # with the old prefix as its own, or with a bucket it does not read, it is
  # refused.
  mariadb-cluster-restore =
    let
      restored =
        replicas:
        manifests (mariadb {
          bucket = { };
          config = {
            inherit replicas;
            restore = {
              prefix = "data/old";
              binaryLogs = replicas > 1;
              targetTime = "2026-12-20T10:00:00Z";
            };
          };
        });
      from = replicas: (mariadbOf (restored replicas)).spec.bootstrapFrom;
      archives = lib.listToAttrs (
        map (o: lib.nameValuePair o.metadata.name o.spec) (ofKind "PointInTimeRecovery" (restored 3))
      );
      refused = [
        {
          config.restore = {
            prefix = "data/old";
            binaryLogs = false;
          };
        }
        {
          bucket = { };
          config.restore = {
            prefix = "data/mariadb";
            binaryLogs = false;
          };
        }
        # Only the user knows whether the old instance archived its logs.
        {
          bucket = { };
          config.restore.prefix = "data/old";
        }
        {
          bucket = { };
          restoreBucket = { };
        }
        # The replay stops the replicas, and only a backup can fill them again.
        {
          restoreBucket = { };
          config = {
            replicas = 3;
            restore = {
              prefix = "data/old";
              binaryLogs = true;
            };
          };
        }
        {
          bucket = { };
          config = {
            replicas = 3;
            replication.recoverReplicas = false;
            restore = {
              prefix = "data/old";
              binaryLogs = true;
            };
          };
        }
      ];
    in
    (
      (from 1).s3.prefix == "data/old/backups"
      && (from 1).targetRecoveryTime == "2026-12-20T10:00:00Z"
      && (from 3).pointInTimeRecoveryRef.name == "mariadb-restore-binlogs"
      && !((from 3) ? s3)
      && archives.mariadb-restore-binlogs.storage.s3.prefix == "data/old/binlogs"
      && archives.mariadb-restore-binlogs.strictMode
      && archives.mariadb-binlogs.storage.s3.prefix == "data/mariadb/binlogs"
      && builtins.all (args: evalFails (mariadb args)) refused
      # The old prefix in another bucket is not its own.
      && !evalFails (mariadb {
        bucket = { };
        restoreBucket.bucket = "old-backups";
        config.restore = {
          prefix = "data/mariadb";
          binaryLogs = false;
        };
      })
      # Without a replay the replicas are complete.
      && !evalFails (mariadb {
        restoreBucket = { };
        config = {
          replicas = 3;
          restore = {
            prefix = "data/old";
            binaryLogs = false;
          };
        };
      })
    )
    || throw "mariadb-cluster restore: ${
      builtins.toJSON {
        one = from 1;
        three = from 3;
        inherit archives;
      }
    }";

  # existingData names the server to start from and marks the MariaDB for the
  # admission policy. Kix gives the primary up to the operator after that.
  mariadb-cluster-existing-data =
    let
      old = servers: primary: { existingData = { inherit servers primary; }; };
      messages =
        config:
        failedMessages {
          package = clusterPackage;
          instanceName = "mariadb";
          inherit config;
        };
      objectOf =
        config:
        mariadbOf (
          manifests (mariadb {
            inherit config;
          })
        );
      three = objectOf (old 3 1 // { replicas = 3; });
      one = objectOf (old 1 0 // { replicas = 1; });
      key = "mariadb-cluster/existing-data";
      archived =
        backup:
        mariadb {
          bucket = { };
          config = old 3 1 // {
            replicas = 3;
            inherit backup;
          };
        };
    in
    (
      three.spec.replication.primary.podIndex == 1
      && three.metadata.annotations ? ${key}
      && three.metadata.annotations.${kixKeys.cedeFields} == "spec.replication.primary.podIndex"
      && one.metadata.annotations ? ${key}
      && !(one.spec ? replication)
      && !((objectOf { }).metadata.annotations ? ${key})
      && says "one server cannot become several" (messages (old 1 0 // { replicas = 3; }))
      && says "replicas is 5" (messages (old 3 1 // { replicas = 5; }))
      && says "no server with that number" (messages (old 3 2 // { replicas = 2; }))
      && messages (old 3 1 // { replicas = 2; }) == [ ]
      # The path of the earlier instance holds its logs.
      && evalFails (archived { })
      && !evalFails (archived {
        prefix = "data/mariadb-2";
      })
    )
    || throw "existing data: ${builtins.toJSON { inherit one three; }}";

  # No pod that Kix makes beside the servers matches the selector of the
  # operator's Services (name "mariadb" and the instance), also for an instance
  # that is itself called "mariadb".
  mariadb-cluster-services-reach-servers-only =
    let
      all = manifests (mariadb {
        config.metrics.enabled = true;
        modules = [ withPrometheus ];
      });
      templates = map (o: o.spec.template.metadata.labels) (
        builtins.filter (o: o ? spec.template.metadata.labels) all
      );
      selected =
        labels:
        labels."app.kubernetes.io/name" or null == "mariadb"
        && labels."app.kubernetes.io/instance" or null == "mariadb";
    in
    (
      builtins.any (l: l."app.kubernetes.io/component" or null == "exporter") templates
      && !builtins.any selected templates
    )
    || throw "pods beside the servers: ${builtins.toJSON templates}";

  # A staging volume reaches the backup, the copy for replicas, and a restore,
  # with the class of the data volumes unless it names one.
  mariadb-cluster-staging-volume =
    let
      all = manifests (mariadb {
        bucket = { };
        config = {
          replicas = 3;
          storage.storageClass = "fast";
          backup.stagingVolume.size = "50Gi";
          restore = {
            prefix = "data/old";
            binaryLogs = true;
          };
        };
      });
      want.persistentVolumeClaim = {
        accessModes = [ "ReadWriteOnce" ];
        resources.requests.storage = "50Gi";
        storageClassName = "fast";
      };
      backups = map (b: b.spec.stagingStorage or null) (ofKind "PhysicalBackup" all);
      plain = ofKind "PhysicalBackup" (
        manifests (mariadb {
          bucket = { };
        })
      );
    in
    (
      builtins.length backups == 3
      && builtins.all (s: s == want) backups
      && (mariadbOf all).spec.bootstrapFrom.stagingStorage == want
      && builtins.all (b: !(b.spec ? stagingStorage)) plain
    )
    || throw "staging volume: ${builtins.toJSON backups}";

  # Under an enforcer, MariaDB is open between the servers and from the
  # operator, the agent from the operator only, and a store outside the cluster
  # opens its port for the servers and not for the operator.
  mariadb-cluster-network-policy =
    let
      all = manifests (mariadb {
        bucket = { };
        config.replicas = 3;
        modules = [ cilium ];
      });
      policy = name: (byName name (ofKind "CiliumNetworkPolicy" all)).spec;
      portsOf = rule: map (p: p.port) (builtins.head (rule.toPorts or [ { ports = [ ]; } ])).ports;
      inherit (policy "mariadb-operand-ingress") ingress;
      inherit (policy "mariadb-operand-egress") egress;
      operatorEgress = (policy "data-mariadb-operator-egress").egress;
      toWorld443 = builtins.any (r: (r.toEntities or [ ]) == [ "world" ] && portsOf r == [ "443" ]);
    in
    (
      map portsOf ingress == [
        [ "3306" ]
        [
          "3306"
          "5555"
        ]
      ]
      &&
        (builtins.elemAt ingress 1).fromEndpoints == [
          {
            matchLabels = {
              "app.kubernetes.io/component" = "controller";
              "app.kubernetes.io/instance" = "mariadb-operator";
              "app.kubernetes.io/name" = "mariadb-operator";
              "k8s:io.kubernetes.pod.namespace" = "mariadb-system";
            };
          }
        ]
      && toWorld443 egress
      && !toWorld443 operatorEgress
    )
    || throw "network policy: ${builtins.toJSON { inherit ingress egress operatorEgress; }}";

  # An imported operator is refused, because it has no definitions or pod
  # labels to read.
  mariadb-cluster-operator-dependency =
    (
      evalFails (mariadb {
        modules = [
          {
            instances.mariadb-system.mariadb-operator = {
              package = lib.mkForce (eval.mkImport { out.release = "26.10.2"; });
              aliases = [ "mariadbOperator" ];
            };
          }
        ];
      })
      && !evalFails (mariadb { })
    )
    || throw "mariadb-cluster operator dependency: the import passed, or the control failed";

  # The rules select the exporter's job, need a prometheus dependency and
  # metrics.enabled, and grow with the servers and with backups. A schedule Kix
  # cannot measure needs maxBackupAge.
  mariadb-cluster-alerts =
    let
      clusterWith =
        {
          config ? { },
          bucket ? null,
          modules ? [ withPrometheus ],
        }:
        mariadb { inherit config bucket modules; };
      rulesOf = args: alertRulesOf "PrometheusRule" "mariadb" (manifests (clusterWith args));
      one = rulesOf { config.replicas = 1; };
      three = rulesOf { config.replicas = 3; };
      backup = rulesOf {
        config.replicas = 1;
        bucket = { };
      };
      sel = ''namespace="data",job="mariadb-exporter"'';
      archived = rulesOf {
        config.replicas = 3;
        bucket = { };
      };
      serverRules = removeAttrs backup [
        "MariaDBBackupMissing"
        "MariaDBNotReady"
      ];
      monthly = {
        backup.schedule = "0 0 1 * *";
      };
    in
    (
      allSelect sel serverRules
      && allSelect sel (removeAttrs three [ "MariaDBNotReady" ])
      && lib.hasInfix ''kind="MariaDB",namespace="data",name="mariadb"'' one.MariaDBNotReady.expr
      && one ? MariaDBDown
      && !(one ? MariaDBServerDown)
      && !(one ? MariaDBBackupMissing)
      && three ? MariaDBServerDown
      && three ? MariaDBNoWritablePrimary
      && three ? MariaDBReplicationBroken
      && backup ? MariaDBBackupMissing
      && !(backup ? MariaDBBackupBehindPrimaryChange)
      && archived ? MariaDBBackupBehindPrimaryChange
      && archived ? MariaDBArchiveIncomplete
      && !(backup ? MariaDBArchiveIncomplete)
      && rulesOf { modules = [ ]; } == null
      && rulesOf { config.metrics.enabled = false; } == null
      && evalFails (clusterWith {
        config = monthly;
        bucket = { };
      })
      && !evalFails (clusterWith {
        config = lib.recursiveUpdate monthly { metrics.maxBackupAge = "63d"; };
        bucket = { };
      })
    )
    || throw "mariadb-cluster alerts: one ${builtins.toJSON (builtins.attrNames one)}, three ${builtins.toJSON (builtins.attrNames three)}, backup ${builtins.toJSON (builtins.attrNames backup)}";

  # A database from a SOPS password: the application gets the login in its own
  # namespace, the operator's objects sit beside the server, the database is
  # kept on deletion, and the application is ordered after the Grant.
  mariadb-database-consumer =
    let
      cluster = mariadb {
        config.replicas = 3;
        modules = [
          (databaseIn {
            ns = "apps";
            consumer = true;
          })
        ];
      };
      all = manifests cluster;
      only = kind: builtins.head (ofKind kind all);
      credentials = byName "app-db-credentials" (ofKind "Secret" all);
      serverSecret = byName "app-db-apps-password" (ofKind "Secret" all);
      grantHash = builtins.unsafeDiscardStringContext cluster.instances.apps.app-db.raw.grant.out.identityHash;
      probe = byName "app-probe" (ofKind "Job" all);
      env = builtins.listToAttrs (
        map (e: lib.nameValuePair e.name e) (builtins.head probe.spec.template.spec.containers).env
      );
    in
    (
      credentials.metadata.namespace == "apps"
      && serverSecret.metadata.namespace == "data"
      && serverSecret.metadata.labels ? "k8s.mariadb.com/watch"
      && (only "Database").metadata.namespace == "data"
      && (only "Database").spec.name == "apps_app-db"
      && (only "Database").spec.cleanupPolicy == "Skip"
      && (only "Database").spec.characterSet == "utf8mb4"
      && (only "User").spec.passwordSecretKeyRef.name == "app-db-apps-password"
      && (only "User").spec.cleanupPolicy == "Delete"
      # The Grant must change with requireTLS, which creates the user again.
      && (only "Grant").metadata.annotations."mariadb-database/require-tls" == "false"
      # An unescaped underscore in GRANT matches any character.
      && (only "Grant").spec.database == "apps\\_app-db"
      && env.DB_HOST.value == "mariadb-primary.data.svc.cluster.local"
      && env.DB_NAME.value == "apps_app-db"
      && env.MYSQL_PWD.valueFrom.secretKeyRef.name == "app-db-credentials"
      && lib.hasInfix grantHash (dependsOn probe)
    )
    || throw "mariadb-database consumer: ${
      builtins.toJSON {
        inherit env;
        grant = (only "Grant").spec;
        dependsOn = dependsOn probe;
      }
    }";

  # Instances of one name in two namespaces share a server without sharing a
  # database or a user, and so do names that differ only in where the dash
  # falls. Two instances that name one database or one user fail the build.
  mariadb-database-two-namespaces =
    let
      two =
        first: second:
        mariadb {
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
      sameName =
        config:
        mariadb {
          modules = map (ns: databaseIn { inherit ns config; }) [
            "apps"
            "web"
          ];
        };
      names =
        cluster: lib.sort lib.lessThan (map (d: d.spec.name) (ofKind "Database" (manifests cluster)));
      got = {
        dashes = names (two { } { });
        same = names (sameName { });
      };
    in
    (
      got.dashes == [
        "team-a_chat"
        "team_a-chat"
      ]
      &&
        got.same == [
          "apps_app-db"
          "web_app-db"
        ]
      && evalFails (sameName {
        database = "chat";
      })
      && evalFails (sameName {
        user = "chat";
      })
      && evalFails (two { user = "chat"; } { user = "chat"; })
      && !evalFails (two { user = "chat"; } { user = "Chat"; })
    )
    || throw "two databases: ${builtins.toJSON got}";

  # Without a SOPS file the package renders no Secret, so the site's Secret
  # must also hold the username. MariaDB's own databases and users, a name it
  # cannot hold, and a server that is no mariadb-cluster are refused.
  mariadb-database-refusals =
    let
      withDatabase = args: mariadb { modules = [ (databaseIn ({ ns = "apps"; } // args)) ]; };
      messages =
        config:
        failedMessages {
          package = databasePackage;
          instanceName = "app-db";
          inherit config;
        };
      got = {
        fine = messages { };
        database = messages { database = "mysql"; };
        user = messages { user = "root"; };
        long = messages { database = lib.concatStrings (lib.replicate 65 "a"); };
      };
      site = withDatabase {
        sops = false;
        keys = [
          "username"
          "password"
        ];
      };
      secretNames = map (s: s.metadata.name) (ofKind "Secret" (manifests site));
      imported = mariadb {
        modules = [
          (databaseIn { ns = "apps"; })
          { instances.data.mariadb.package = lib.mkForce (eval.mkImport { out = importOut; }); }
        ];
      };
    in
    (
      got.fine == [ ]
      && says "MariaDB keeps for itself" got.database
      && says "a user of its own" got.user
      && says "which is 65 characters" got.long
      && evalFails imported
      && evalFails (withDatabase {
        sops = false;
      })
      && !evalFails site
      && !builtins.elem "app-db-credentials" secretNames
      && !builtins.elem "app-db-apps-password" secretNames
    )
    || throw "mariadb-database refusals: ${builtins.toJSON { inherit got secretNames; }}";

  # A consumer states the servers and versions it supports. Another server, a
  # version outside the range, and a missing field are refused by name.
  mysql-database-accept =
    let
      mysql8 = {
        mysql = {
          minVersion = "8.0";
          belowVersion = "9";
          source = "the Ghost documentation";
        };
      };
      onMariadb = importOut // {
        server = "mariadb";
        version = "12.3.4";
      };
      got = {
        fine = acceptMessages mysql8 importOut;
        lowest = acceptMessages mysql8 (importOut // { version = "8.0"; });
        otherServer = acceptMessages mysql8 onMariadb;
        tooNew = acceptMessages mysql8 (importOut // { version = "9.1"; });
        tooOld = acceptMessages mysql8 (importOut // { version = "5.7.44"; });
        both = acceptMessages (mysql8 // { mariadb = { }; }) onMariadb;
        noServer = acceptMessages mysql8 (removeAttrs importOut [ "server" ]);
      };
      badList = servers: !(builtins.tryEval (contract.helpers.accept servers ? assertions)).success;
      badRange =
        servers:
        !(builtins.tryEval (
          builtins.deepSeq ((contract.helpers.accept servers).assertions (depOf importOut)) true
        )).success;
    in
    (
      got.fine == [ ]
      && got.lowest == [ ]
      && got.both == [ ]
      && says "is on MariaDB 12.3.4" got.otherServer
      && says "MySQL 8.0 or later, below 9 (the Ghost documentation)" got.otherServer
      && says "is on MySQL 9.1" got.tooNew
      && says "is on MySQL 5.7.44" got.tooOld
      && says "server is missing" got.noServer
      && !badList mysql8
      && badRange { postgres = { }; }
      && badRange { mysql.min = "8"; }
      && badRange { }
    )
    || throw "mysqlDatabase accept: ${builtins.toJSON got}";

  # The MariaDB carries the major.minor of its image.
  mariadb-data-version =
    let
      got = dataVersionsOf (
        manifests (mariadb {
          config.image = {
            tag = "11.8.3";
            digest = null;
          };
        })
      );
    in
    got == { "MariaDB/mariadb" = "11.8"; } || throw "mariadb-data-version: ${builtins.toJSON got}";
}
