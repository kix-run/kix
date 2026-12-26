# percona-mongodb-cluster: a MongoDB replica set run by the Percona Operator for
# MongoDB, as one psmdb.percona.com PerconaServerMongoDB.
#
# The operator creates the StatefulSet `<instance>-rs0`, its volume claims,
# and the headless Service `<instance>-rs0`, which gives each member a DNS name.
# The package references that Service, so consumers wait for the replica set
# and get network policy to the MongoDB pods. Apps should depend on a
# `percona-mongodb-database` instance (alias `mongodbDatabase`) instead of this
# package, whose credentials administer every database.
#
# Dependencies:
#   perconaMongodbOperator (required)
#                               a managed `percona-mongodb-operator` instance.
#   systemUsers (required)      a secret in this namespace with the names and
#                               passwords of the five users the operator works
#                               as. The keys are listed below.
#   encryptionKey (required)    a secret in this namespace with the key
#                               `encryption-key`: 32 random bytes in base64
#                               (`openssl rand -base64 32`). MongoDB encrypts
#                               its data files with it. Without this key the
#                               volumes cannot be read, so keep a copy, and
#                               never change it for a replica set that has
#                               data: a deploy looks healthy, and each member
#                               then fails at its next restart. For a new key,
#                               create a new replica set and restore a
#                               `logical` backup into it.
#   memberKey (required)        a secret in this namespace with the key
#                               `mongodb-key` (`openssl rand -base64 756`).
#                               The members log in to each other with it, and
#                               it gives full access, so make one for each
#                               replica set. It cannot be in the Secret of
#                               `encryptionKey`.
#   certificateAuthority (required)
#                               a secret in this namespace with the CA that
#                               signs the members' certificates. With
#                               cert-manager its keys are `tls.crt` and
#                               `tls.key`. Without, they are `ca.crt` and
#                               `ca.key`, and its name is
#                               `<instance>-ca-cert`. See "Certificates".
#   certManager (optional)      the cert-manager instance, when the cluster
#                               has one. It issues the certificates of a new
#                               replica set. For one that already runs, see
#                               "Certificates".
#   storageClasses (optional)   the class of the data volumes when
#                               `storage.storageClass` is null.
#   prometheus (optional)       a metrics exporter, its ServiceMonitor, and
#                               alerts while `metrics.enabled`.
#   storageCredentials          a secret in this namespace with the keys
#                               `AWS_ACCESS_KEY_ID` and
#                               `AWS_SECRET_ACCESS_KEY`. Required when
#                               `backup` is set.
#   endpointService (optional)  an S3 store in the cluster, as an instance
#                               whose root is its Service, such as `garage`,
#                               when `backup` is set. For `garage`, set
#                               `backup.region` to its region, `garage` by
#                               default.
#
# Minimal instance:
#
#   instances.data = {
#     mongodb = {
#       package = packages.experimental.percona-mongodb-cluster;
#       deps.systemUsers = ref.data.mongodb-system-users;
#       deps.encryptionKey = ref.data.mongodb-encryption-key;
#       deps.memberKey = ref.data.mongodb-member-key;
#       deps.certificateAuthority = ref.data.mongodb-ca-cert;
#       config.caCertificate = builtins.readFile ./mongodb-ca.crt;
#     };
#     mongodb-ca-cert = {
#       package = packages.secret;
#       config = {
#         source = ./secrets/mongodb-ca.sops.yaml;
#         keys = [ "ca.crt" "ca.key" ];
#       };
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
#     mongodb-member-key = {
#       package = packages.secret;
#       config = {
#         source = ./secrets/mongodb-member-key.sops.yaml;
#         keys = [ "mongodb-key" ];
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
# PodDisruptionBudget that lets one pod go at a time. Applications connect to
# every member by name, so a changed number of members restarts them.
#
# CPU: MongoDB 5.0 and later need a processor with AVX on x86-64, and
# ARMv8.2-A on arm64. On an older processor mongod stops with an illegal
# instruction.
#
# TLS: every connection uses it (`requireTLS`), and clients log in with a
# password. They need no certificate of their own, because the package sets
# `net.tls.allowConnectionsWithoutCertificates`. For an application that
# cannot use TLS, set `extraSpec.tls.mode = "preferTLS"`, which also accepts
# connections without it. Applications, the exporter, and the bootstrap Job
# check the members' certificates. The operator and the members do not check
# them (upstream's default for `tls.allowInvalidCertificates`), and the
# members rely on `memberKey` instead.
#
# Certificates: the operator signs the members' certificates with the CA in
# `certificateAuthority`, or has cert-manager sign them with it, and
# `out.caCertificate` gives clients the certificate to check them against.
# Make a CA with OpenSSL 3:
#
#   openssl genrsa -traditional -out ca.key 4096
#   openssl req -x509 -new -key ca.key -days 3650 -subj "/CN=MongoDB CA" \
#     -out mongodb-ca.crt
#
# The operator reads the key only in this format, which starts with
# `BEGIN RSA PRIVATE KEY`. The certificates it signs have no end date, so
# connections fail when the CA expires. Certificates from cert-manager last 90
# days (`extraSpec.tls.certValidityDuration`), and each renewal restarts the
# members one at a time.
#
# The operator decides at the first deploy who signs, and uses any
# cert-manager it finds. With one that Kix does not run, wire
# `deps.certManager` to a `kix.mkImport` with the Issuer definition in
# `crds`, or the operator has it make another CA. When cert-manager comes to a
# cluster that already runs a replica set, the operator goes on signing: keep
# `ca.crt` and `ca.key` in the Secret, and add `tls.crt` and `tls.key` with
# the same content. To hand the certificates over to cert-manager, delete the
# Secrets named in step 3 below. The members then restart one at a time.
#
# Replacing the CA: the members restart one at a time, and on a three-member
# test set no write failed.
#
#   1. Set `caCertificate` to the old and the new certificate, one after the
#      other, and deploy. Applications restart and trust both.
#   2. Put the new CA in `certificateAuthority` and deploy. When the operator
#      signs, the members restart now.
#   3. Delete the Secrets `<instance>-ssl`, `<instance>-ssl-internal`, and,
#      with `backup` set, `<instance>-pbm`. They come back with new
#      certificates. Wait until every member has restarted.
#   4. Set `caCertificate` to the new certificate alone, and deploy. Before
#      step 3 is done, this deploy fails, because the bootstrap Job of a
#      `percona-mongodb-database` refuses the old certificate.
#
# Replacing the member key: write the old and the new key into `mongodb-key`
# as two lines, `- <old key>` and `- <new key>`, each key without line
# breaks, and deploy. The operator does not restart the members for a new key.
# Wait two minutes, so that every node has the new file, and delete the MongoDB
# pods one at a time, each when the one before is ready. Then write the new key
# alone into `mongodb-key`, deploy, and delete the pods in the same way.
#
# Backups: with `backup` set, a Percona Backup for MongoDB agent beside each
# member writes scheduled backups and the oplog to the store. To restore,
# create a PerconaServerMongoDBRestore that names a PerconaServerMongoDBBackup
# (`kubectl get psmdb-backup -n <namespace>`). Restoring a `physical` backup
# stops every member until it is done, and needs the `encryptionKey` from the
# time of the backup. When a backup came due while no operator ran, the operator
# takes one as soon as it is back, if there was an earlier scheduled backup.
#
# Restoring to a moment between two backups: name the last backup before that
# moment, and add `pitr: { type: date, date: "2026-01-31 12:00:00" }`, in UTC, to
# the `spec` of the restore. The oplog has to be in the store first. Wait until
# `status.latestRestorableTime` of the backup is later than the moment.
#
# After a restore: a `logical` restore replaces the collections in the backup, and
# leaves the collections that were created later. Drop those yourself. After a
# `physical` restore, the PerconaServerMongoDBRestore is `ready` before MongoDB
# is. Wait until the PerconaServerMongoDB is `ready` too.
#
# Deleting a backup: with `backup.keep` set, deleting a scheduled
# PerconaServerMongoDBBackup, or its namespace, also deletes its files in the
# store, and the oplog up to the end of that backup. With `backup.keep` null the
# files stay.
#
# Restoring when the PerconaServerMongoDBBackup is gone, such as after the
# namespace was deleted: deploy the instance again with the same `backup`
# settings and Secrets, and create a restore that names the folder of the backup
# in the store, `<destinationPath>/<namespace>/<instance>/<time>`:
#
#   apiVersion: psmdb.percona.com/v1
#   kind: PerconaServerMongoDBRestore
#   metadata: { name: from-files, namespace: data }
#   spec:
#     clusterName: mongodb
#     storageName: main
#     backupSource:
#       type: logical
#       destination: s3://mongodb-backups/data/mongodb/2026-01-31T00:00:21Z
#
# `pitr` works here too, beside `backupSource`. When only the replica set was
# deleted, the bootstrap Job of each `percona-mongodb-database` is still there and
# does not run again, so applications cannot log in until the restore is done.
#
# Users after a restore: a `logical` restore replaces every MongoDB user,
# except the backup user it logs in as, with those in the backup. Restore with
# the `systemUsers` values from the time of the backup, because the operator
# logs in with them. Then run the bootstrap Job of each
# `percona-mongodb-database` again (see that package), so that applications get
# their current password.
#
# Backup memory: the agent sizes its upload buffers by the CPUs of the node.
# The package backs up and restores one collection at a time and sets GOMEMLIMIT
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
# the primary last. MongoDB moves up one major version at a time, and supports no
# way back, so a deploy with an older major.minor version stops with `[K3398]`.
# Take a backup before the upgrade. After the new
# major version has run well, set `extraSpec.upgradeOptions.setFCV = true`: the
# operator then raises MongoDB's feature compatibility version, which the next
# major version needs, and going back is no longer possible. Remove the setting
# before the next major upgrade, or the operator raises the version as soon as
# that upgrade has rolled out.
#
# Network policy: with an enforcer, the package opens MongoDB (TCP 27017)
# between the members and from the operator, and egress to the backup store
# from the MongoDB pods and from the operator, which deletes old backups
# itself. Consumers get egress to the members through the Service reference.
#
# `out`:
#   out.hosts          each member as host:port.
#   out.replicaSet     the replica set name, `rs0`.
#   out.systemUsers    the `systemUsers` secret, for percona-mongodb-database.
#   out.clusterName    the PerconaServerMongoDB's name.
#   out.tls            true: clients connect with TLS.
#   out.caCertificate  the CA certificate clients check the members against.
#   out.extraImages    the images the operator runs in the MongoDB pods.
#   out.version        the MongoDB version `image.tag` names.
#
# Alerts: with a prometheus dependency and `metrics.enabled`, a PrometheusRule
# `<instance>-alerts`, described in alerts.nix.
#
# Escape hatches: `settings`, merged over mongod.conf, `extraReplset`, merged
# over the replica set, `extraSpec`, merged over the PerconaServerMongoDB
# spec, `backup.extraStorage`, merged over the store's settings, and
# `backup.configuration`, merged over the backup agent's options. The fields
# each refuses are listed on it.
#
# Limits: one replica set. Sharding, arbiters, non-voting and hidden members,
# search, and access from outside the cluster are refused, because the network
# policy, the metrics, and `out.hosts` would not cover their pods. Backups take
# access keys only: the operator reads the store from its own pod too, so a
# cloud identity on the MongoDB pods would not cover it. Untested: Amazon S3
# itself.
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

  replicaSet = "rs0";
  serviceName = "${name}-${replicaSet}";
  # The operator refuses a longer name (clusterNameMaxLen in
  # pkg/apis/psmdb/v1/psmdb_defaults.go upstream).
  maxNameLength = 50 - builtins.stringLength replicaSet;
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

  # The Secret in which the operator looks for a CA before it makes one
  # (ManualCASecretName in pkg/psmdb/tls/tls.go upstream).
  caSecretName = "${name}-ca-cert";

  # Where the exporter finds the CA certificate.
  exporterCaDirectory = "/etc/mongodb-ca";

  contains = part: text: builtins.length (lib.splitString part text) > 1;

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
    name = "percona-mongodb-cluster";
    description = "MongoDB replica set run by the Percona Operator for MongoDB (PerconaServerMongoDB)";
    owner = "platform";
    defaultAliases = [ "mongodb" ];
    lifecycle = "stateful";
  };

  assertions =
    { config, ... }:
    [
      {
        assertion = builtins.stringLength name <= maxNameLength;
        message = "The instance name \"${name}\" is ${toString (builtins.stringLength name)} characters. The Percona Operator adds the replica set name \"${replicaSet}\" to it, and leaves ${toString maxNameLength} characters for the instance name.";
        fix = "Shorten the instance name to at most ${toString maxNameLength} characters.";
      }
      {
        assertion = builtins.match "[a-z]([-a-z0-9]*[a-z0-9])?" name != null;
        message = "The operator names a Service \"${serviceName}\" after this instance, and Kubernetes does not accept that name for a Service.";
        fix = "Rename the instance. Use lowercase letters, digits, and dashes, and start with a letter.";
      }
      {
        assertion = kix.image.version config.image != null;
        option = "image.tag";
        message = "image.tag \"${builtins.unsafeDiscardStringContext config.image.tag}\" names no MongoDB version that Kix can read, so applications cannot check that they support it.";
        fix = "Use a tag that names the version, such as \"8.0.38-16\".";
      }
      {
        assertion =
          contains "-----BEGIN CERTIFICATE-----" config.caCertificate
          && !(contains "PRIVATE KEY-----" config.caCertificate);
        option = "caCertificate";
        message =
          if contains "PRIVATE KEY-----" config.caCertificate then
            "caCertificate contains a private key, and Kix would publish it to every application that uses this MongoDB."
          else
            "caCertificate is not a certificate in PEM format, so applications could not check that they talk to this MongoDB.";
        fix = "Set caCertificate to the text of the CA certificate alone, such as builtins.readFile ./mongodb-ca.crt. It starts with -----BEGIN CERTIFICATE-----.";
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

  options = import ./options.nix { inherit lib kix availability; };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        perconaMongodbOperator,
        systemUsers,
        encryptionKey,
        memberKey,
        certificateAuthority,
        certManager ? null,
        storageClasses ? null,
        prometheus ? null,
        storageCredentials ? null,
        endpointService ? null,
        ...
      }:
      let
        operator =
          if perconaMongodbOperator.out ? operandSelectors then
            perconaMongodbOperator.out
          else
            scope.fail {
              dependency = "perconaMongodbOperator";
              message = "The perconaMongodbOperator dependency is not a percona-mongodb-operator instance (for example, because it uses kix.mkImport), so Kix cannot create the PerconaServerMongoDB resource.";
              fix = "Set deps.perconaMongodbOperator = ref.<namespace>.<instance> to a packages.experimental.percona-mongodb-operator instance.";
            };
        operatorScope = scope.forService perconaMongodbOperator;
        instanceOf = dep: "${dep._meta.namespaceName}/${dep._meta.instanceName}";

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
        memberLogin = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "memberKey";
          dep = memberKey;
          keys = [ "mongodb-key" ];
        };
        # The operator names each volume after its Secret, and Kubernetes
        # refuses a pod with two volumes of one name.
        _keySecretsCheck =
          if
            builtins.unsafeDiscardStringContext memberLogin.out.name
            != builtins.unsafeDiscardStringContext key.out.name
          then
            null
          else
            scope.fail {
              dependency = "memberKey";
              message = "The memberKey and encryptionKey dependencies are both the Secret \"${key.out.name}\". The operator mounts each key as a volume named after its Secret, and Kubernetes refuses a pod with two volumes of the same name.";
              fix = "Put the key `mongodb-key` in a Secret of its own, and set deps.memberKey to it.";
            };
        # cert-manager reads the CA of an Issuer from `tls.crt` and `tls.key`.
        # The operator, which signs when there is no cert-manager, reads
        # `ca.crt` and `ca.key`.
        caKeys =
          if certManager != null then
            [
              "tls.crt"
              "tls.key"
            ]
          else
            [
              "ca.crt"
              "ca.key"
            ];
        ca = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "certificateAuthority";
          dep = certificateAuthority;
          keys = caKeys;
        };
        _caNameCheck =
          if certManager != null || builtins.unsafeDiscardStringContext ca.out.name == caSecretName then
            null
          else
            scope.fail {
              dependency = "certificateAuthority";
              message = "The certificateAuthority dependency is the Secret \"${ca.out.name}\", but the operator reads the CA only from a Secret named \"${caSecretName}\". Without that Secret, the operator makes its own CA, and applications refuse the members' certificates.";
              fix = "Name the Secret \"${caSecretName}\". For a packages.secret, that is the name of its instance: instances.${ns}.${caSecretName}.";
            };

        issuerDefinition =
          certManager.out.crds.Issuer or (scope.fail {
            dependency = "certManager";
            message = "deps.certManager has no out.crds.Issuer, so Kix cannot create the Issuer that signs the members' certificates.";
            fix = "Point deps.certManager at a packages.experimental.cert-manager instance: deps.certManager = ref.<namespace>.<instance>. For a cert-manager that Kix does not run, add { group = \"cert-manager.io\"; kind = \"Issuer\"; plural = \"issuers\"; version = \"v1\"; holdsData = false; } to the crds list of its kix.mkImport.";
          });

        tlsMode = config.extraSpec.tls.mode or "requireTLS";
        _tlsModeCheck =
          if
            builtins.elem tlsMode [
              "requireTLS"
              "preferTLS"
            ]
          then
            null
          else
            scope.fail {
              option = "extraSpec.tls.mode";
              message = "extraSpec.tls.mode is \"${toString tlsMode}\", and this package supports only \"requireTLS\" and \"preferTLS\". With \"allowTLS\", the members connect to each other without TLS. With \"disabled\", applications cannot connect, because they use TLS.";
              fix = "Remove extraSpec.tls.mode to require TLS, or set it to \"preferTLS\" to accept connections without TLS too.";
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
            let
              arg = if storageCredentials != null then "storageCredentials" else "endpointService";
              dep = instanceOf (if storageCredentials != null then storageCredentials else endpointService);
              wired = lib.concatStringsSep " and " (
                lib.optional (storageCredentials != null) "deps.storageCredentials"
                ++ lib.optional (endpointService != null) "deps.endpointService"
              );
            in
            scope.fail {
              option = "backup";
              message = "The ${arg} dependency is the instance ${dep}, but backup is null, so no backups are taken.";
              fix = "To turn backups on, set backup.destinationPath, such as \"s3://<bucket>/${name}\". To go without backups, remove ${wired}. If this instance does not set deps.${arg}, Kix chose ${dep} because its name or one of its aliases is \"${arg}\": give ${dep} another name, or remove that alias.";
            }
          else if !backupOn then
            null
          else if inClusterStore && bk.endpointUrl != null then
            scope.fail {
              option = "backup.endpointUrl";
              message = "backup.endpointUrl and the endpointService dependency both say where to store backups.";
              fix = "To use the store in the cluster, remove backup.endpointUrl. To use the store at backup.endpointUrl, remove the endpointService dependency.";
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
              message = "The endpointService dependency is the instance ${instanceOf endpointService}, which is not a Service with pods behind it, so Kix cannot allow the operator to reach the store.";
              fix = "Set deps.endpointService to the instance that runs the S3 server, such as a packages.experimental.garage instance. For a store outside the cluster, remove deps.endpointService and set backup.endpointUrl.";
            };

        endpointUrl =
          if inClusterStore then
            let
              inherit (endpointService.out) url;
              scheme = bk.endpointScheme;
            in
            # A Service publishes a function that builds its URL. A package
            # such as garage publishes the URL itself.
            if builtins.isFunction url then
              url { scheme = if scheme != null then scheme else "http"; }
            else if scheme == null then
              url
            else
              "${scheme}://${lib.removePrefix "http://" (lib.removePrefix "https://" url)}"
          else
            bk.endpointUrl;
        endpoint =
          let
            parsed = kix.endpoints.parseUrl endpointUrl;
          in
          if endpointUrl == null then
            null
          else if parsed == null && inClusterStore then
            scope.fail {
              dependency = "endpointService";
              message = "The endpointService dependency is the instance ${instanceOf endpointService}, whose out.url \"${endpointUrl}\" is not an http or https URL with a host and an optional numeric port.";
              fix = "Set deps.endpointService to an instance that publishes such a URL, such as a packages.experimental.garage instance.";
            }
          else if parsed == null then
            scope.fail {
              option = "backup.endpointUrl";
              message = "backup.endpointUrl \"${endpointUrl}\" is not a URL with a host and an optional numeric port.";
              fix = "Write backup.endpointUrl as https://<host>[:<port>].";
            }
          else
            parsed;

        # The port of a store outside the cluster. Null for one inside.
        storeWorldPort =
          if inClusterStore then
            null
          else if endpointUrl == null then
            443
          else if
            kix.endpoints.isClusterHost clusterConfig.clusterDomain endpoint.host
            && kix.endpoints.egressEnforced scope
          then
            scope.fail {
              option = "backup.endpointUrl";
              message = "backup.endpointUrl is \"${endpointUrl}\", an address inside the cluster. For backup.endpointUrl, Kix writes a network policy that allows only addresses outside the cluster, so backups could not reach this store.";
              fix = "Remove backup.endpointUrl, and set deps.endpointService = ref.<namespace>.<instance> to the instance that runs the store.";
            }
          else
            endpoint.port;

        location = builtins.match "s3://([^/]+)/?(.*)" bk.destinationPath;
        parentFolder = lib.removeSuffix "/" (builtins.elemAt location 1);
        # Every replica set is named rs0, and Percona Backup for MongoDB files
        # the oplog under that name. Two replica sets in one folder would mix
        # their oplogs, and each would delete the other's.
        folder = if bk.folder != null then bk.folder else "${ns}/${name}";
        storeBase = {
          bucket = builtins.head location;
          prefix = lib.optionalString (parentFolder != "") "${parentFolder}/" + folder;
          inherit (bk) region;
          credentialsSecret = credentials.out.name;
        }
        // lib.optionalAttrs (endpointUrl != null) {
          # The `minio` store type takes host:port here and the scheme in
          # `secure` (e2e-tests/demand-backup-physical-minio-native upstream).
          endpointUrl = lib.removePrefix "http://" (lib.removePrefix "https://" endpointUrl);
          secure = endpoint.scheme == "https";
        };
        # Percona Backup for MongoDB talks to a store that is not Amazon S3
        # through its own client, with the type `minio`.
        storeType = if endpointUrl == null then "s3" else "minio";
        store = {
          type = storeType;
          ${storeType} = kix.mergeGuarded {
            inherit scope;
            option = "backup.extraStorage";
            locked =
              lib.mapAttrsToList
                (field: use: {
                  path = [ field ];
                  inherit use;
                })
                {
                  bucket = "backup.destinationPath";
                  prefix = "backup.folder";
                  region = "backup.region";
                  endpointUrl = if inClusterStore then "deps.endpointService" else "backup.endpointUrl";
                  secure = if inClusterStore then "backup.endpointScheme" else "backup.endpointUrl";
                  credentialsSecret = "deps.storageCredentials";
                };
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
              message = "extraReplset.env sets HOME, which the package sets to \"/\" so that mongosh writes its files to a volume. When mongosh cannot write to its home directory, the operator cannot start the replica set.";
              fix = "Remove HOME from extraReplset.env.";
            }
          else
            [ mongoshHome ] ++ extra;

        # mongod also reads `net.tls.mode` written as one name, which the
        # locks below do not see. A server parameter may have any name.
        dottedSettings =
          let
            find =
              path: attrs:
              lib.concatLists (
                lib.mapAttrsToList (
                  name: value:
                  let
                    here = path ++ [ name ];
                  in
                  if here == [ "setParameter" ] then
                    [ ]
                  else if lib.hasInfix "." name then
                    [ (lib.concatMapStringsSep "." (n: if lib.hasInfix "." n then "\"${n}\"" else n) here) ]
                  else if builtins.isAttrs value then
                    find here value
                  else
                    [ ]
                ) attrs
              );
          in
          find [ ] config.settings;
        _dottedSettingsCheck =
          if dottedSettings == [ ] then
            null
          else
            scope.fail {
              option = "settings";
              message = "settings contains names with a dot: ${lib.concatStringsSep ", " dottedSettings}. Kix cannot check such a name against the settings this package controls, and mongod does not start when the same setting is also written as nested sections.";
              fix = "Remove the quotation marks, so that each part of the name is an attribute of its own: settings.${
                lib.replaceStrings [ "\"" ] [ "" ] (builtins.head dottedSettings)
              } = <value>;";
            };

        mongodConfig =
          kix.mergeGuarded
            {
              inherit scope;
              option = "settings";
              locked = [
                [
                  "net"
                  "port"
                ]
                {
                  path = [
                    "net"
                    "tls"
                    "mode"
                  ];
                  use = "extraSpec.tls.mode";
                }
                # The old name of `net.tls`. mongod does not start with both.
                [
                  "net"
                  "ssl"
                ]
                [
                  "replication"
                  "replSetName"
                ]
              ]
              ++
                map
                  (field: [
                    "net"
                    "tls"
                    field
                  ])
                  [
                    "allowConnectionsWithoutCertificates"
                    "certificateKeyFile"
                    "CAFile"
                    "clusterFile"
                    "clusterCAFile"
                  ]
              ++
                map
                  (field: [
                    "security"
                    field
                  ])
                  [
                    "authorization"
                    "clusterAuthMode"
                    "keyFile"
                    "enableEncryption"
                    "encryptionKeyFile"
                    # Other places for the encryption key. With `vault`, the
                    # operator starts mongod without encryption (containerArgs
                    # in pkg/psmdb/container.go upstream).
                    "vault"
                    "kmip"
                    # mongod then accepts clients that do not log in.
                    "transitionToAuth"
                  ];
            }
            {
              # The operator starts mongod with a CA file, and mongod then
              # refuses a client without a certificate of its own.
              net.tls.allowConnectionsWithoutCertificates = true;
            }
            config.settings;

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
                {
                  path = [ "configuration" ];
                  use = "settings";
                }
                # The `inMemory` engine keeps no data on the volume.
                [
                  "storage"
                  "engine"
                ]
                [ "serviceAccountName" ]
                [ "expose" ]
                # The operator gives these pods another component label, which
                # no policy or Service of this package selects
                # (pkg/naming/labels.go upstream).
                [ "arbiter" ]
                [ "nonvoting" ]
                [ "hidden" ]
              ];
            }
            (
              {
                name = replicaSet;
                size = config.replicas;
                inherit (config) resources;
                # mongod.conf is YAML, and YAML accepts JSON.
                configuration = builtins.seq _dottedSettingsCheck (builtins.toJSON mongodConfig);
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
                # Its pods have a label of their own too, and the operator
                # writes a login for them into the `systemUsers` Secret.
                [ "search" ]
                {
                  path = [
                    "secrets"
                    "users"
                  ];
                  use = "deps.systemUsers";
                }
                {
                  path = [
                    "secrets"
                    "encryptionKey"
                  ];
                  use = "deps.encryptionKey";
                }
                {
                  path = [
                    "secrets"
                    "keyFile"
                  ];
                  use = "deps.memberKey";
                }
                # The operator signs nothing for a Secret it did not make, so
                # `certificateAuthority` would have no effect.
                [
                  "secrets"
                  "ssl"
                ]
                [
                  "secrets"
                  "sslInternal"
                ]
                [
                  "secrets"
                  "sslPBM"
                ]
                # Turns TLS off, whatever `tls.mode` says
                # (pkg/apis/psmdb/v1/psmdb_defaults.go upstream).
                [ "allowUnsafeConfigurations" ]
                [
                  "tls"
                  "certManagementPolicy"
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
              ]
              ++ lib.optional (certManager != null) {
                path = [
                  "tls"
                  "issuerConf"
                ];
                use = "deps.certManager";
              };
            }
            (
              {
                # The operator applies the behavior of this release to the
                # resource.
                crVersion = operator.release;
                image = kix.image.ref config.image;
                clusterServiceDNSSuffix = "svc.${clusterConfig.clusterDomain}";
                updateStrategy = "SmartUpdate";
                # `disabled` stops the operator from asking check.percona.com
                # for versions and changing the image on its own.
                upgradeOptions.apply = "disabled";
                secrets = {
                  users = users.out.name;
                  encryptionKey = builtins.seq _keySecretsCheck key.out.name;
                  # Without a key file, the members log in to each other with
                  # their certificates. Every replica set of this operator has
                  # the same certificate subject, so any certificate of the
                  # same CA could then act as a member, with full access.
                  keyFile = memberLogin.out.name;
                };
                tls = {
                  mode = tlsMode;
                }
                # Without an issuer of ours, the operator has cert-manager
                # make a new CA and write it over the one in the Secret
                # (createSSLByCertManager in
                # pkg/controller/perconaservermongodb/ssl.go upstream).
                // lib.optionalAttrs (certManager != null) {
                  issuerConf = {
                    name = self.caIssuer.out.name;
                    kind = "Issuer";
                    group = "cert-manager.io";
                  };
                };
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
                      # Unset, a restore takes at least 256 MiB of download
                      # buffers for each CPU (pbm/storage/download.go).
                      maxDownloadBufferMb = 256;
                    };
                  } bk.configuration;
                  pitr.enabled = bk.pointInTimeRecovery;
                  tasks = [
                    {
                      # The operator keeps running a schedule as it first
                      # read it until the schedule, the store, or this name
                      # changes (createOrUpdateBackupTaskAt in
                      # pkg/controller/perconaservermongodb/backup.go). So the
                      # name changes with every other field a backup copies.
                      name = "scheduled-${bk.type}" + lib.optionalString (bk.keep == null) "-keep-all";
                      enabled = true;
                      inherit (bk) schedule type;
                      storageName = "main";
                      # Without `retention`, deleting a backup object also
                      # deletes its files (GetRetention in
                      # pkg/apis/psmdb/v1/psmdb_types.go). A count of 0
                      # deletes no backup.
                      retention = {
                        type = "count";
                        count = if bk.keep == null then 0 else bk.keep;
                        deleteFromStorage = bk.keep != null;
                      };
                    }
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

        # The PerconaServerMongoDB has no field that names this Secret, so it
        # lists the Secret in `requires`. If the operator ran before the
        # Secret existed, it would make a CA of its own.
        caSecret = builtins.seq _caNameCheck (
          scope.mkSecretRef {
            inherit (ca.out) name;
            keys = caKeys;
          }
        );

        caIssuer =
          if certManager == null then
            null
          else
            scope.mkCR issuerDefinition {
              name = "${name}-ca";
              spec.ca.secretName = self.caSecret.out.name;
            };

        cluster = builtins.seq _unreadBackup (
          builtins.seq _tlsModeCheck (
            if placementProblems != [ ] then
              scope.fail placementProblems
            else
              scope.mkCR operator.crds.PerconaServerMongoDB {
                inherit name spec;
                # MongoDB does not support a downgrade of its free edition (the
                # downgrade page in the release notes of each major version).
                dataVersion = kix.image.minorVersion config.image;
                requires = [ self.caSecret ];
                # On deletion the operator scales the replica set down from the
                # last member to the first. The finalizer that would delete the
                # volume claims stays off.
                extra.metadata.finalizers = [ "percona.com/delete-psmdb-pods-in-order" ];
              }
          )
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

        exporterCa =
          if metricsOn then
            scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "${exporterName}-ca";
              data."ca.crt" = config.caCertificate;
            }
          else
            null;

        exporter =
          if metricsOn then
            {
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
                            map (
                              host: "--mongodb.uri=mongodb://${host}/admin?tls=true&tlsCAFile=${exporterCaDirectory}/ca.crt"
                            ) hosts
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
            |> kix.withMounts [
              (kix.mount.configMap self.exporterCa {
                name = "mongodb-ca";
                mountPath = exporterCaDirectory;
                readOnly = true;
              })
            ]
            |> scope.mkDeployment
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
            tls = true;
            inherit (config) caCertificate;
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
