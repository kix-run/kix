# psmdb-cluster: a MongoDB replica set run by the Percona Operator for
# MongoDB, as one psmdb.percona.com PerconaServerMongoDB.
#
# The operator creates the StatefulSet `<instance>-rs0`, its volume claims,
# and the headless Service `<instance>-rs0`, which gives each member a DNS name.
# The package references that Service, so consumers wait for the replica set
# and get network policy to the MongoDB pods. Apps should depend on a
# `psmdb-database` instance (alias `mongodbDatabase`) instead of this package,
# whose credentials administer every database.
#
# Dependencies:
#   psmdbOperator (required)    a managed `psmdb-operator` instance.
#   systemUsers (required)      a secret in this namespace with the names and
#                               passwords of the five users the operator works
#                               as. The keys are listed below.
#   encryptionKey (required)    a secret in this namespace with the key
#                               `encryption-key`: 32 random bytes in base64
#                               (`openssl rand -base64 32`). MongoDB encrypts
#                               its data files with it. Without this key the
#                               volumes cannot be read, so keep a copy.
#   storageClasses (optional)   the class of the data volumes when
#                               `storage.storageClass` is null.
#   prometheus (optional)       a metrics exporter, its ServiceMonitor, and
#                               alerts while `metrics.enabled`.
#   storageCredentials          a secret in this namespace with the keys
#                               `AWS_ACCESS_KEY_ID` and
#                               `AWS_SECRET_ACCESS_KEY`. Required when
#                               `backup` is set.
#   endpointService (optional)  an S3 store in the cluster, as an instance
#                               whose root is its Service, when `backup` is
#                               set.
#
# Minimal instance:
#
#   instances.data = {
#     mongodb = {
#       package = packages.experimental.psmdb-cluster;
#       deps.systemUsers = ref.data.mongodb-system-users;
#       deps.encryptionKey = ref.data.mongodb-encryption-key;
#     };
#     mongodb-system-users = {
#       package = packages.secret;
#       config = {
#         source = ./secrets/mongodb-system-users.sops.yaml;
#         keys = [
#           "MONGODB_BACKUP_USER" "MONGODB_BACKUP_PASSWORD"
#           "MONGODB_CLUSTER_ADMIN_USER" "MONGODB_CLUSTER_ADMIN_PASSWORD"
#           "MONGODB_CLUSTER_MONITOR_USER" "MONGODB_CLUSTER_MONITOR_PASSWORD"
#           "MONGODB_DATABASE_ADMIN_USER" "MONGODB_DATABASE_ADMIN_PASSWORD"
#           "MONGODB_USER_ADMIN_USER" "MONGODB_USER_ADMIN_PASSWORD"
#         ];
#       };
#     };
#     mongodb-encryption-key = {
#       package = packages.secret;
#       config = {
#         source = ./secrets/mongodb-encryption-key.sops.yaml;
#         keys = [ "encryption-key" ];
#       };
#     };
#   };
#
# System users: the operator generates a value for each key it does not find
# in the `systemUsers` Secret and writes it there, so the package requires all
# ten. It creates the users with these names. After a changed password, the
# operator updates the user in MongoDB once the replica set is ready.
#
# Placement: with more than one member, the pods spread over nodes and zones
# as the availability level asks, and the operator writes a
# PodDisruptionBudget that lets one pod go at a time.
#
# CPU: MongoDB 5.0 and later need a processor with AVX on x86-64, and
# ARMv8.2-A on arm64. On an older processor mongod stops with an illegal
# instruction.
#
# TLS: the operator issues its own certificates, and the members use them
# between themselves (`preferTLS`). Clients connect without TLS: the operator
# starts mongod with a CA file, and mongod then asks each TLS client for a
# certificate of its own, which consumers do not have.
#
# Backups: with `backup` set, a Percona Backup for MongoDB agent beside each
# member writes scheduled backups and the oplog to the store. To restore,
# create a PerconaServerMongoDBRestore that names a PerconaServerMongoDBBackup
# (`kubectl get psmdb-backup -n <namespace>`). The operator skips a backup that
# comes due while no operator runs.
#
# Backup memory: the agent sizes its buffers by the CPUs of the node. The
# package backs up and restores one collection at a time and sets GOMEMLIMIT
# to 80% of `backup.resources.limits.memory`. With the default limit, a
# backup and a restore of 600 MB on a node with 32 CPUs reached 934 MiB of
# 1 GiB. A node with more CPUs needs a higher limit.
#
# A restore that was killed: when the agent stops in the middle of a restore,
# its lock stays in the `pbmLock` collection of the `admin` database, and the
# operator then holds every later backup. Delete the PerconaServerMongoDBRestore,
# then the lock, as the database admin:
# `db.getSiblingDB("admin").pbmLock.deleteMany({ type: "restore" })`.
#
# Metrics: one exporter Deployment, `<instance>-exporter`, connects to every
# member as the cluster monitor user, and Prometheus scrapes it once per
# member. It is separate from the MongoDB pods, so a new exporter image or a
# new password does not restart MongoDB. Each member gives about 5,800 series.
#
# Upgrades: a new patch release of the image rolls the members one at a time,
# the primary last. MongoDB moves up one major version at a time, and does not
# go back to an older major version.
#
# Network policy: with an enforcer, the package opens MongoDB (TCP 27017)
# between the members and from the operator, and egress to the backup store
# from the MongoDB pods and from the operator, which deletes old backups
# itself. Consumers get egress to the members through the Service reference.
#
# `out`:
#   out.hosts          each member as host:port.
#   out.replicaSet     the replica set name, `rs0`.
#   out.systemUsers    the `systemUsers` secret, for psmdb-database.
#   out.clusterName    the PerconaServerMongoDB's name.
#   out.selector       the MongoDB pods' labels.
#   out.tls            false: clients connect without TLS.
#   out.extraImages    the images the operator runs in the MongoDB pods.
#   out.version        the MongoDB version `image.tag` names.
#
# Alerts: with a prometheus dependency and `metrics.enabled`, a PrometheusRule
# `<instance>-alerts`, described in alerts.nix.
#
# Escape hatches: `extraReplset`, merged over the replica set, `extraSpec`,
# merged over the PerconaServerMongoDB spec, `backup.extraStorage`, merged
# over the store's settings, and `backup.configuration`, merged over the
# backup agent's options. The fields each refuses are listed on it.
#
# Limits: one replica set. Sharding, arbiters, and access from outside the
# cluster are not modelled. Backups take access keys only: the operator reads
# the store from its own pod too, so a cloud identity on the MongoDB pods would
# not cover it. Untested: `physical` backups and Amazon S3 itself.
#
# root = the PerconaServerMongoDB.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  name = scope.instanceName;
  ns = scope.namespaceName;

  # The PerconaServerMongoDB fields this package writes are those of the
  # operator's 1.24 release.
  supportedRelease = "1.24";

  replicaSet = "rs0";
  serviceName = "${name}-${replicaSet}";
  exporterName = "${name}-exporter";

  mongodbPort = 27017;
  exporterPort = 9216;

  # The user and group of the MongoDB and backup images.
  uid = 1001;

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

  storageKeys = [
    "AWS_ACCESS_KEY_ID"
    "AWS_SECRET_ACCESS_KEY"
  ];

  tcp = port: {
    inherit port;
    protocol = "TCP";
  };

  containerSecurity = {
    allowPrivilegeEscalation = false;
    capabilities.drop = [ "ALL" ];
    readOnlyRootFilesystem = true;
    runAsNonRoot = true;
    runAsUser = uid;
  };

  scheduleOk =
    schedule:
    if lib.hasPrefix "@" schedule then
      builtins.match "@(yearly|annually|monthly|weekly|daily|midnight|hourly)" schedule != null
    else
      builtins.length (
        builtins.filter builtins.isString (builtins.split "[[:space:]]+" (lib.trim schedule))
      ) == 5;
in
{
  meta = {
    name = "psmdb-cluster";
    description = "MongoDB replica set run by the Percona Operator for MongoDB (PerconaServerMongoDB)";
    owner = "platform";
    defaultAliases = [ "mongodb" ];
    lifecycle = "stateful";
  };

  assertions =
    { config, ... }:
    [
      {
        assertion =
          builtins.stringLength serviceName <= 50 && builtins.match "[a-z]([-a-z0-9]*[a-z0-9])?" name != null;
        message = "The Percona Operator names the StatefulSet and the Service \"${serviceName}\" after this instance and allows at most 50 lowercase letters, digits, and dashes, starting with a letter. That is ${toString (builtins.stringLength serviceName)} characters.";
        fix = "Rename the instance to a name of at most 46 characters.";
      }
      {
        assertion = kix.image.version config.image != null;
        option = "image.tag";
        message = "image.tag \"${builtins.unsafeDiscardStringContext config.image.tag}\" does not start with a MongoDB version, so databases on this replica set cannot report which version they run on.";
        fix = "Use a tag that starts with the version, such as \"8.0.38-16\".";
      }
    ]
    ++ lib.optionals (config.backup != null) [
      {
        assertion = scheduleOk config.backup.schedule;
        option = "backup.schedule";
        message = "backup.schedule is \"${config.backup.schedule}\", which is not five cron fields or a name such as \"@daily\".";
        fix = "Write minute, hour, day of month, month, and day of week, such as \"0 2 * * *\" for 02:00 UTC every day.";
      }
    ];

  # An imported operator has no out.release; the build refuses it first.
  deps.psmdbOperator.assertions = dep: [
    {
      assertion = !(dep.out ? release) || lib.versions.majorMinor dep.out.release == supportedRelease;
      message = "This package writes the PerconaServerMongoDB fields of Percona Operator for MongoDB ${supportedRelease}, and the psmdbOperator dependency runs ${dep.out.release}.";
      fix = "Update kix/packages/experimental/psmdb-cluster for that release.";
    }
  ];

  options = import ./options.nix { inherit lib kix availability; };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        psmdbOperator,
        systemUsers,
        encryptionKey,
        storageClasses ? null,
        prometheus ? null,
        storageCredentials ? null,
        endpointService ? null,
        ...
      }:
      let
        operator =
          if psmdbOperator.out ? operandSelectors then
            psmdbOperator.out
          else
            scope.fail {
              dependency = "psmdbOperator";
              message = "The psmdbOperator dependency has no out.operandSelectors, as with an import. This package reads the operator's CRD handle and pod labels from it.";
              fix = "Wire a managed psmdb-operator instance with deps.psmdbOperator = ref.<namespace>.<instance>.";
            };
        operatorScope = scope.forService psmdbOperator;

        podSelector = operator.operandSelectors.replset name replicaSet;

        users = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "systemUsers";
          dep = systemUsers;
          keys = systemUserKeys;
        };
        key = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "encryptionKey";
          dep = encryptionKey;
          keys = [ "encryption-key" ];
        };

        storageClass =
          if config.storage.storageClass != null then
            config.storage.storageClass
          else if storageClasses != null then
            storageClasses.out.storageClassName
          else
            null;

        bk = config.backup;
        backupOn = bk != null;
        agentMemory = bk.resources.limits.memory or null;
        inClusterStore = backupOn && endpointService != null;

        credentials = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "storageCredentials";
          dep =
            if storageCredentials == null then
              scope.fail {
                dependency = "storageCredentials";
                message = "backup is set, and this instance has no storageCredentials dependency, so the backup agents cannot log in to the store.";
                fix = "Add a secret or secret-ref instance in namespace ${ns} with the keys ${lib.concatStringsSep " and " storageKeys}, and wire it with deps.storageCredentials = ref.${ns}.<instance>. Or set backup = null.";
              }
            else
              storageCredentials;
          keys = storageKeys;
        };

        _unreadBackup =
          if !backupOn && (storageCredentials != null || endpointService != null) then
            scope.fail {
              option = "backup";
              message = "A storageCredentials or endpointService dependency is wired and backup is null, so nothing reads it and no backup is taken.";
              fix = "Set backup.destinationPath to turn backups on, or remove the dependency.";
            }
          else if !backupOn then
            null
          else if inClusterStore && bk.endpointUrl != null then
            scope.fail {
              option = "backup.endpointUrl";
              message = "backup.endpointUrl and the endpointService dependency both name a store.";
              fix = "Remove backup.endpointUrl to use the store in the cluster, or remove deps.endpointService.";
            }
          else if !inClusterStore && bk.endpointScheme != null then
            scope.fail {
              option = "backup.endpointScheme";
              message = "backup.endpointScheme is set, and this instance has no endpointService dependency, so nothing reads it.";
              fix = "Wire the store in the cluster with deps.endpointService = ref.<namespace>.<instance>, or remove backup.endpointScheme and write the scheme in backup.endpointUrl.";
            }
          else
            null;

        # The Service behind endpointService, for the operator's own access.
        # The MongoDB pods' access follows from the address in the custom
        # resource.
        storeService =
          let
            root = endpointService.raw.root or { };
            service = root.resource or root;
            manifest = service.rawManifest or { };
          in
          if (manifest.kind or null) == "Service" && (manifest.spec.selector or { }) != { } then
            manifest
          else
            scope.fail {
              dependency = "endpointService";
              message = "The endpointService dependency's root is not a Service that selects pods, so the package cannot let the operator reach the store.";
              fix = "Wire an instance whose root is its S3 Service. For a store outside the cluster, remove the dependency and set backup.endpointUrl.";
            };

        endpointUrl =
          if inClusterStore then
            endpointService.out.url {
              scheme = if bk.endpointScheme != null then bk.endpointScheme else "http";
            }
          else
            bk.endpointUrl;
        endpoint = if endpointUrl == null then null else kix.endpoints.parseUrl endpointUrl;

        # The port of a store outside the cluster. Null for one inside.
        storeWorldPort =
          if inClusterStore then
            null
          else if endpointUrl == null then
            443
          else if endpoint == null then
            scope.fail {
              option = "backup.endpointUrl";
              message = "backup.endpointUrl \"${endpointUrl}\" is not a URL with a host and an optional numeric port.";
              fix = "Write it as https://<host>[:<port>].";
            }
          else if
            kix.endpoints.isClusterHost clusterConfig.clusterDomain endpoint.host
            && kix.endpoints.egressEnforced scope
          then
            scope.fail {
              option = "backup.endpointUrl";
              message = "backup.endpointUrl is \"${endpointUrl}\", a host inside the cluster. This cluster blocks outgoing traffic that no network policy allows, and backup.endpointUrl opens only stores outside the cluster.";
              fix = "Remove backup.endpointUrl and wire the store with deps.endpointService = ref.<namespace>.<instance>.";
            }
          else
            endpoint.port;

        location = builtins.match "s3://([^/]+)/?(.*)" bk.destinationPath;
        prefix = lib.removeSuffix "/" (builtins.elemAt location 1);
        storeBase = {
          bucket = builtins.head location;
          inherit (bk) region;
          credentialsSecret = credentials.out.name;
        }
        // lib.optionalAttrs (prefix != "") { inherit prefix; }
        // lib.optionalAttrs (endpointUrl != null) {
          # The `minio` store type takes host:port here and the scheme in
          # `secure` (e2e-tests/demand-backup-physical-minio-native upstream).
          endpointUrl = lib.removePrefix "http://" (lib.removePrefix "https://" endpointUrl);
          secure = lib.hasPrefix "https://" endpointUrl;
        };
        # Percona Backup for MongoDB talks to a store that is not Amazon S3
        # through its own client, with the type `minio`.
        storeType = if endpointUrl == null then "s3" else "minio";
        store = {
          type = storeType;
          ${storeType} = kix.mergeGuarded {
            inherit scope;
            option = "backup.extraStorage";
            locked = map (f: [ f ]) [
              "bucket"
              "prefix"
              "region"
              "endpointUrl"
              "secure"
              "credentialsSecret"
            ];
          } storeBase bk.extraStorage;
        };

        spread = lib.optionals (config.replicas > 1) (
          kix.availability.spreadConstraints {
            level = availability;
            selector = podSelector;
            topology = clusterConfig.cluster.topology;
          }
        );

        # The operator reads mongosh's standard output to decide whether the
        # first member is the primary (handleReplsetInit in
        # pkg/controller/perconaservermongodb/mgo.go). On a read-only root
        # filesystem mongosh prints a warning there when it cannot write to
        # its home directory, and the replica set never finishes starting. With
        # this home it writes to the volume the operator mounts at /.mongodb.
        mongoshHome = {
          name = "HOME";
          value = "/";
        };
        replsetEnv =
          let
            extra = config.extraReplset.env or [ ];
          in
          if builtins.any (e: (e.name or null) == "HOME") extra then
            scope.fail {
              option = "extraReplset.env";
              message = "extraReplset.env sets HOME, which the package sets to \"/\". With another home directory, mongosh cannot write its files and the operator cannot start the replica set.";
              fix = "Remove HOME from extraReplset.env.";
            }
          else
            [ mongoshHome ] ++ extra;

        replset =
          kix.mergeGuarded
            {
              inherit scope;
              option = "extraReplset";
              locked = [
                [ "name" ]
                {
                  path = [ "size" ];
                  use = "replicas";
                }
                {
                  path = [ "resources" ];
                  use = "resources";
                }
                {
                  path = [ "volumeSpec" ];
                  use = "storage";
                }
                [ "serviceAccountName" ]
                [ "expose" ]
              ];
            }
            (
              {
                name = replicaSet;
                size = config.replicas;
                inherit (config) resources;
                serviceAccountName = self.serviceAccount.out.name;
                volumeSpec.persistentVolumeClaim = {
                  resources.requests.storage = toString config.storage.size;
                }
                // lib.optionalAttrs (storageClass != null) { storageClassName = storageClass; };
                # The operator's own anti-affinity is off, so the derived
                # spread is the only placement rule.
                affinity.antiAffinityTopologyKey = "none";
                podDisruptionBudget.maxUnavailable = 1;
                podSecurityContext = {
                  runAsNonRoot = true;
                  runAsUser = uid;
                  runAsGroup = uid;
                  fsGroup = uid;
                  fsGroupChangePolicy = "OnRootMismatch";
                  seccompProfile.type = "RuntimeDefault";
                };
                containerSecurityContext = containerSecurity;
                env = replsetEnv;
              }
              // lib.optionalAttrs (spread != [ ]) { topologySpreadConstraints = spread; }
            )
            (removeAttrs config.extraReplset [ "env" ]);

        placementProblems = kix.availability.operandProblems {
          level = availability;
          what = "The MongoDB replica set `${name}`";
          option = "extraReplset";
          inherit (config) replicas;
          podSpec = {
            topologySpreadConstraints = replset.topologySpreadConstraints or [ ];
          }
          // lib.optionalAttrs (replset.affinity ? advanced) { affinity = replset.affinity.advanced; };
          podLabels = podSelector;
          namespace = ns;
          topology = clusterConfig.cluster.topology;
          zones = clusterConfig.cluster.capabilities.availabilityZones or null;
        };

        spec =
          kix.mergeGuarded
            {
              inherit scope;
              locked = [
                [ "crVersion" ]
                {
                  path = [ "image" ];
                  use = "image";
                }
                [ "initImage" ]
                {
                  path = [ "replsets" ];
                  use = "extraReplset";
                }
                {
                  path = [ "backup" ];
                  use = "backup";
                }
                [ "sharding" ]
                [
                  "secrets"
                  "users"
                ]
                [
                  "secrets"
                  "encryptionKey"
                ]
                [
                  "tls"
                  "mode"
                ]
                [ "clusterServiceDNSSuffix" ]
                [ "clusterServiceDNSMode" ]
                [ "unmanaged" ]
                [ "pause" ]
                [
                  "upgradeOptions"
                  "apply"
                ]
                [
                  "unsafeFlags"
                  "replsetSize"
                ]
              ];
            }
            (
              {
                # The operator applies the behavior of this release to the
                # resource, and refuses one more than two minors behind it.
                crVersion = operator.release;
                image = kix.image.ref config.image;
                clusterServiceDNSSuffix = "svc.${clusterConfig.clusterDomain}";
                updateStrategy = "SmartUpdate";
                # `disabled` stops the operator from asking check.percona.com
                # for versions and changing the image on its own.
                upgradeOptions.apply = "disabled";
                secrets = {
                  users = users.out.name;
                  encryptionKey = key.out.name;
                };
                tls.mode = "preferTLS";
                storageScaling.enableVolumeScaling = true;
                initContainerSecurityContext = containerSecurity;
                replsets = [ replset ];
                backup = {
                  enabled = backupOn;
                  image = kix.image.ref config.backupImage;
                }
                // lib.optionalAttrs backupOn {
                  inherit (bk) resources;
                  containerSecurityContext = containerSecurity;
                  storages.main = store;
                }
                # The backup agent is a Go program whose garbage collector does
                # not see the container's memory limit. A restore of 600 MB went
                # over 1Gi without this. The agent's variables have no field of
                # their own, and the operator sources this script before it
                # starts the agent (build/pbm-entry.sh upstream).
                // lib.optionalAttrs (backupOn && agentMemory != null) {
                  hookScript.script = "export GOMEMLIMIT=${
                    toString (kix.parseQuantity "memory" agentMemory * 8 / 10)
                  }";
                }
                // lib.optionalAttrs backupOn {
                  configuration = lib.recursiveUpdate {
                    # The agent sizes its work by the node's CPUs, whatever
                    # the container's limits are: one collection at a time
                    # for every two CPUs (cmd/pbm-agent/main.go upstream),
                    # and for each of them one 10 MiB upload buffer for
                    # every two CPUs (pbm/storage/mio/minio.go).
                    backupOptions = {
                      numParallelCollections = 1;
                      # Required beside any other backup option. 10 is
                      # upstream's default.
                      oplogSpanMin = 10;
                    };
                    restoreOptions = {
                      numParallelCollections = 1;
                      # Unset, a restore takes 256 MiB of download buffers
                      # for each CPU (pbm/storage/download.go).
                      maxDownloadBufferMb = 256;
                    };
                  } bk.configuration;
                  pitr.enabled = bk.pointInTimeRecovery;
                  tasks = [
                    (
                      {
                        name = "scheduled";
                        enabled = true;
                        inherit (bk) schedule type;
                        storageName = "main";
                      }
                      // lib.optionalAttrs (bk.keep != null) {
                        retention = {
                          type = "count";
                          count = bk.keep;
                          deleteFromStorage = true;
                        };
                      }
                    )
                  ];
                };
              }
              // lib.optionalAttrs (config.image.pullPolicy != null) {
                imagePullPolicy = config.image.pullPolicy;
              }
              # The operator refuses a replica set of fewer than three members
              # without this flag.
              // lib.optionalAttrs (config.replicas < 3) { unsafeFlags.replsetSize = true; }
            )
            config.extraSpec;

        # Read only when the scope has an enforcer (kix.operandPolicy).
        netpol = scope.networkPolicyEnforcer.netpol;
        mongodbPorts = [ (tcp mongodbPort) ];
        worldStoreRules =
          (netpol.translateIntentRules {
            intents.store.egress = [
              {
                to = "world";
                ports = [ (tcp storeWorldPort) ];
              }
            ];
          }).egressRules;

        # The store's container ports, which network policy matches.
        storePorts = map (
          p:
          let
            target = p.targetPort or p.port;
          in
          if builtins.isInt target then
            tcp target
          else
            scope.fail {
              dependency = "endpointService";
              message = "The Service ${storeService.metadata.name} behind the endpointService dependency names its targetPort \"${target}\", and network policy needs the number.";
              fix = "Give the Service a numeric targetPort, or build it with kix.service.fromWorkload.";
            }
        ) (storeService.spec.ports or [ ]);
        storeNamespace = storeService.metadata.namespace;

        hosts = map (
          i: "${name}-${replicaSet}-${toString i}.${self.service.out.fqdn}:${toString mongodbPort}"
        ) (lib.range 0 (config.replicas - 1));

        metricsOn = config.metrics.enabled && prometheus != null;
        exporterLabels = scope.selectorLabels // {
          "app.kubernetes.io/component" = "exporter";
        };
      in
      {
        # No pod of the replica set calls the Kubernetes API.
        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
          extra.automountServiceAccountToken = false;
        };

        cluster = builtins.seq _unreadBackup (
          if placementProblems != [ ] then
            scope.fail placementProblems
          else
            scope.mkCR operator.crds.PerconaServerMongoDB {
              inherit name spec;
              # On deletion the operator scales the replica set down from the
              # last member to the first. The finalizer that would delete the
              # volume claims stays off.
              extra.metadata.finalizers = [ "percona.com/delete-psmdb-pods-in-order" ];
            }
        );

        service = scope.mkServiceRef {
          name = serviceName;
          selector = podSelector;
          ports = mongodbPorts;
          requires = [ self.cluster ];
        };

        operandEgress = kix.operandPolicy {
          inherit scope;
          name = "${name}-operand-egress";
          operandOf = self.cluster;
          selector = podSelector;
          egress = [
            netpol.dnsEgressRule
            (netpol.mkServiceEgressRule {
              selector = podSelector;
              namespace = ns;
              sourceNamespace = ns;
              ports = mongodbPorts;
            })
          ]
          ++ lib.optionals (backupOn && storeWorldPort != null) worldStoreRules;
        };
        operandIngress = kix.operandPolicy {
          inherit scope;
          name = "${name}-operand-ingress";
          operandOf = self.cluster;
          selector = podSelector;
          ingress = [
            (netpol.mkCallerIngressRule {
              callerSelector = podSelector;
              callerNamespace = ns;
              ports = mongodbPorts;
            })
            (netpol.mkCallerIngressRule {
              callerSelector = operator.podSelector;
              callerNamespace = operatorScope.namespaceName;
              ports = mongodbPorts;
            })
          ];
        };
        # The operator sets up the replica set and its users over MongoDB's
        # own protocol, and reads and deletes backups in the store
        # (pkg/psmdb/backup/pbm.go upstream).
        operatorEgress = kix.operandPolicy {
          scope = operatorScope;
          name = "${ns}-${name}-operator-egress";
          operandOf = null;
          selector = operator.podSelector;
          egress = [
            (netpol.mkServiceEgressRule {
              selector = podSelector;
              namespace = ns;
              sourceNamespace = operatorScope.namespaceName;
              ports = mongodbPorts;
            })
          ]
          ++ lib.optionals (backupOn && storeWorldPort != null) worldStoreRules
          ++ lib.optional inClusterStore (
            netpol.mkServiceEgressRule {
              inherit (storeService.spec) selector;
              namespace = storeNamespace;
              sourceNamespace = operatorScope.namespaceName;
              ports = storePorts;
            }
          );
        };
        # The other end of the operator's rule, in the store's namespace.
        storeIngress =
          if inClusterStore then
            kix.operandPolicy {
              scope = scope.forService endpointService;
              name = "${ns}-${name}-operator-backup-ingress";
              operandOf = null;
              inherit (storeService.spec) selector;
              ingress = [
                (netpol.mkCallerIngressRule {
                  callerSelector = operator.podSelector;
                  callerNamespace = operatorScope.namespaceName;
                  ports = storePorts;
                })
              ];
            }
          else
            null;

        exporter =
          if metricsOn then
            scope.mkDeployment {
              name = exporterName;
              # Prometheus scrapes each member through the exporter, so a
              # second replica would report every series twice.
              availability = {
                max = "none";
                reason = "each scrape of a MongoDB member goes through the exporter, so a second replica would only repeat every series";
              };
              requires = [ self.cluster ];
              spec = {
                replicas = 1;
                selector.matchLabels = exporterLabels;
                template = {
                  metadata = {
                    labels = exporterLabels;
                    annotations = lib.filterAttrs (_: v: v != null) {
                      "checksum/system-users" = users.out.contentHash or null;
                    };
                  };
                  spec = {
                    automountServiceAccountToken = false;
                    enableServiceLinks = false;
                    terminationGracePeriodSeconds = 30;
                    securityContext = {
                      runAsNonRoot = true;
                      runAsUser = 65535;
                      runAsGroup = 65535;
                      seccompProfile.type = "RuntimeDefault";
                    };
                    containers = [
                      (
                        {
                          name = "exporter";
                          image = kix.image.ref config.metrics.image;
                          args =
                            map (host: "--mongodb.uri=mongodb://${host}/admin") hosts
                            ++ [
                              "--collector.diagnosticdata"
                              "--collector.replicasetstatus"
                              "--collector.dbstats"
                              "--no-collector.exporter-metrics"
                            ]
                            ++ lib.optional backupOn "--collector.pbm";
                          env = kix.mkEnvVars {
                            MONGODB_USER = users.out.keyRef "MONGODB_CLUSTER_MONITOR_USER";
                            MONGODB_PASSWORD = users.out.keyRef "MONGODB_CLUSTER_MONITOR_PASSWORD";
                          };
                          ports = [ (kix.port "metrics" exporterPort) ];
                          # `/` answers without asking MongoDB, so a MongoDB
                          # outage does not restart the exporter.
                          livenessProbe.httpGet = {
                            path = "/";
                            port = exporterPort;
                          };
                          readinessProbe.httpGet = {
                            path = "/";
                            port = exporterPort;
                          };
                          inherit (config.metrics) resources;
                          securityContext = {
                            allowPrivilegeEscalation = false;
                            capabilities.drop = [ "ALL" ];
                            readOnlyRootFilesystem = true;
                          };
                        }
                        // lib.optionalAttrs (config.metrics.image.pullPolicy != null) {
                          imagePullPolicy = config.metrics.image.pullPolicy;
                        }
                      )
                    ];
                  };
                };
              };
            }
          else
            null;

        exporterService =
          if metricsOn then
            self.exporter
            |> kix.service.fromWorkload {
              name = exporterName;
              labels."app.kubernetes.io/component" = "exporter";
              ports = [
                {
                  name = "metrics";
                  port = exporterPort;
                  targetPort = "metrics";
                  protocol = "TCP";
                }
              ];
            }
            |> scope.mkResource
          else
            null;

        serviceMonitor =
          if metricsOn then
            prometheus.out.mkServiceMonitor scope {
              inherit name;
              spec = {
                namespaceSelector.matchNames = [ ns ];
                selector.matchLabels = self.exporterService.out.selector;
                endpoints = map (
                  host:
                  {
                    port = "metrics";
                    path = "/scrape";
                    params.target = [ (builtins.unsafeDiscardStringContext host) ];
                    # Name the member, since the scraped address is the
                    # exporter's.
                    relabelings = [
                      {
                        targetLabel = "instance";
                        replacement = builtins.unsafeDiscardStringContext host;
                      }
                    ];
                  }
                  // lib.optionalAttrs (config.metrics.interval != null) { inherit (config.metrics) interval; }
                ) hosts;
              };
            }
          else
            null;

        root = {
          resource = self.cluster;
          requires = [
            self.service
          ]
          ++ builtins.filter (r: r != null) [
            self.operandEgress
            self.operandIngress
            self.operatorEgress
            self.storeIngress
          ];
          out = {
            inherit hosts replicaSet;
            systemUsers = users;
            clusterName = self.cluster.out.name;
            selector = podSelector;
            tls = false;
            extraImages = [
              (kix.image.ref config.image)
            ]
            ++ lib.optional backupOn (kix.image.ref config.backupImage);
            version = kix.image.version config.image;
          };
        };
      }
    )

    ./alerts.nix
  ];
}
