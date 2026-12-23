# mariadb-cluster: one MariaDB server, or a primary with replicas, run by
# mariadb-operator as one k8s.mariadb.com MariaDB.
#
# The operator creates the StatefulSet, the volume claims, and the Services.
# Applications should depend on a `mariadb-database` instance (alias
# `mysqlDatabase`) instead of this package, whose only login is root.
#
# Dependencies:
#   mariadbOperator (required)  a managed `mariadb-operator` instance.
#   systemPasswords (required)  a secret in this namespace. Its keys are:
#                                 root-password         always
#                                 replication-password  with more than one
#                                                       server
#                                 metrics-password      with metrics
#                               The operator writes these into SQL without
#                               escaping them, so use no single quote and no
#                               backslash.
#   storageClasses (optional)   the class of the data volumes when
#                               `storage.storageClass` is null.
#   prometheus (optional)       a metrics exporter, its ServiceMonitor, and
#                               alerts while `metrics.enabled`.
#   s3Bucket (optional)         the bucket for backups
#                               (kix.contracts.experimental.s3Bucket). With
#                               it, backups run on `backup.schedule`, and a
#                               replica that cannot continue is filled again.
#                               Its Secret must be in this namespace.
#   restoreBucket (optional)    the bucket `restore` reads, when it is not
#                               `s3Bucket`.
#
# Minimal instance:
#
#   instances.data = {
#     mariadb = {
#       package = packages.experimental.mariadb-cluster;
#       deps.systemPasswords = ref.data.mariadb-passwords;
#       deps.s3Bucket = ref.data.mariadb-backups;
#     };
#     mariadb-passwords = {
#       package = packages.secret;
#       config = {
#         source = ./secrets/mariadb-passwords.sops.yaml;
#         keys = [ "root-password" "replication-password" "metrics-password" ];
#       };
#     };
#   };
#
# Replication: with more than one server, the replicas follow the primary with
# semi-synchronous replication. A commit returns to the client after one
# replica has the transaction on disk, and the primary shows it to other
# clients only then (rpl_semi_sync_master_wait_point = AFTER_SYNC). When no
# replica confirms within `replication.acknowledgementTimeout`, the primary
# carries on without a confirmation, and a primary that is lost in that state
# loses the transactions no replica has.
#
# Failover: when the primary's pod stops being ready, the operator promotes the
# ready replica that has applied the most, and moves the Service
# `<instance>-primary` to it. A client loses its connections and must connect
# again. When a node is lost, Kubernetes needs 40 to 50 seconds to notice, and
# the failover starts after that. The operator promotes only a replica that is
# ready. A replica stops being ready 20 to 30 seconds after it notices that the
# primary is gone, which is at once for a lost pod and after 60 to 120 seconds
# for a lost node. When the operator has not acted by then, for example because
# it was not running, it promotes nothing until the old primary is back. You can
# promote a replica by hand then. Choose the one with the highest
# `gtidCurrentPos` under `status.replication.replicas` of the MariaDB, because
# what only another server has is lost.
#
# After the loss of a primary, the operator makes each remaining replica read
# the new primary's binary log from the beginning (a fault in 26.10.2). The
# replica stops with error 1950, and the MariaDB is not ready. With `s3Bucket`,
# the operator fills that replica again from a new backup after five minutes.
# Without `s3Bucket` it stays stopped until you repair it. Until one replica
# follows again, the new primary commits without a confirmation. A switch by
# hand or a rolling update does not cause this.
#
# A server starts read-only (semiSyncBootAsReplica), and the operator makes the
# primary writable. An old primary that comes back therefore takes no writes
# beside the new one. It also means that a primary that restarts while no
# operator runs stays read-only until the operator is back.
#
# Galera is refused: the operator archives no binary logs for it, so it has no
# point-in-time recovery. MaxScale is refused: it is under the Business Source
# License, and the operator fails over without it.
#
# Backups: a PhysicalBackup `<instance>-backup` copies the data files with
# mariadb-backup, from a replica when one is ready. To take one now, use a new
# value each time in:
#   kubectl patch physicalbackup <instance>-backup -n <namespace> \
#     --type merge -p '{"spec":{"schedule":{"onDemand":"1"}}}'
# The Job first writes the backup to the node's temporary storage. For a large
# database set `backup.stagingVolume`.
#
# Point-in-time recovery: an agent beside the primary uploads each finished
# binary log, and looks for them every ten minutes. The log in use is not
# uploaded, so losing every server loses the writes since the last upload. A
# binary log is finished at `max_binlog_size` (256 MiB here) or when the
# server restarts. To bound the loss on a quiet server, run FLUSH BINARY
# LOGS on a schedule, or lower `settings.max_binlog_size`. The operator never
# deletes archived logs. Delete them with an expiry rule on the bucket that is
# at least as long as `backup.retention`.
#
# Switching the primary by hand: the operator owns the field that names it.
#   kubectl patch mariadb <instance> -n <namespace> --type merge \
#     -p '{"spec":{"replication":{"primary":{"podIndex":1}}}}'
# Do this only while the MariaDB is ready, or when the primary is lost. The
# operator first makes the primary read-only, and then waits until every replica
# has caught up. When one cannot, nothing can write until you set the field back
# to the number of the current primary.
#
# Five events need action from you.
#
# 1. The primary changed (a failover, a switch by hand, or any rolling update,
#    which switches it too). Take a backup at once. A restore replays only logs
#    of the server that was the primary when the backup was taken, up to the
#    last one it uploaded. Later writes may be in the bucket, but no restore
#    reaches them until a later backup has completed. Without
#    `restore.targetTime`, such a restore still reports success. The alert
#    MariaDBBackupBehindPrimaryChange fires until that backup has completed.
#
# 2. A server was filled again, and is the primary (the alert
#    MariaDBArchiveIncomplete). Its binary logs are numbered from 1 again. The
#    operator finds logs with these numbers in the bucket, does not upload the
#    new ones, and still reports that it archives. Start enough new logs to pass
#    the old numbers, 100 in this example, and then take a backup:
#      kubectl exec -it <instance>-<n> -n <namespace> -c mariadb -- \
#        mariadb -uroot -p -e "$(yes 'FLUSH BINARY LOGS;' | head -n 100)"
#
#    To see how far a restore reaches, compare LAST RECOVERABLE TIME in the
#    output of this command with the current time:
#      kubectl get pointintimerecovery <instance>-binlogs -n <namespace>
#
# 3. You want to restore. Create a new instance with `restore.prefix` set to the
#    `backup.prefix` of the old one (`<namespace>/<instance>` when it set
#    none), `restore.binaryLogs` to say whether the old one archived binary
#    logs, and `restore.targetTime` for a moment in the past. The root
#    password must be the one the old instance had at the time of the backup.
#    Users and grants come back from the backup too, with the privileges they
#    had then. The operator revokes only what it granted itself, so list them
#    with SHOW GRANTS and remove what should not be there. The new instance
#    writes its own backups under its own prefix, which must be empty. Deploy
#    with a longer timeout, such as `kix deploy --timeout 1h`: Kix waits until
#    the data is on the primary.
#    With `restore.binaryLogs` the replicas stop during the replay (error 1950),
#    and the operator fills them again from a new backup. This starts after five
#    minutes. Until the MariaDB is ready again, only the primary has all the
#    data, so start the applications after that.
#
# 4. You want several servers instead of one, or one instead of several.
#    mariadb-operator refuses that change on an instance that exists
#    (`<operator>-topology`), because new servers would start empty.
#      a. Stop the applications, so that nothing writes.
#      b. Take a backup by hand, and wait until its Job has completed.
#      c. Create a second instance with the new `replicas`, `restore.prefix` of
#         the old one, and `restore.binaryLogs = false`.
#      d. Point `deps.mariadb` of each mariadb-database at it, and start the
#         applications.
#
# 5. You delete an instance and want its name again. Kubernetes deletes the
#    servers, and the volume claims `storage-<instance>-<n>` and the backups
#    stay. Before you delete it, note the primary (`kubectl get mariadb`).
#    mariadb-operator refuses to create the new instance over the claims
#    (`<operator>-existing-data`) until you decide:
#      - To use the data, set `existingData` to the earlier number of servers
#        and that primary. The other servers become its replicas, and what only
#        they have is lost.
#      - To start without it, delete the claims. A claim stays in the state
#        Terminating while a finished backup Job still names it. Delete that
#        Job too. The databases and users are then missing although their
#        objects say Ready. To create them again:
#          kubectl annotate database,user,grant --all -n <namespace> \
#            recreate="$(date +%s)" --overwrite
#    Set `backup.prefix` to a new path in both cases. The operator refuses to
#    archive binary logs to a path that holds logs.
#
# When archiving stops, the MariaDB is no longer ready (reason
# ArchiveBinlogsError), and the operator then also stops applying a changed root
# password and renewing certificates before they expire. The alert
# MariaDBNotReady reports this after 30 minutes. To check:
#   kubectl get mariadb -A
#
# More or fewer servers: from several to more, the operator fills each new
# replica from a new backup, so `s3Bucket` is needed. A volume claim left by an
# earlier, larger number stops it. Delete that claim first. From several to
# fewer (two or more), the operator removes the last pods and leaves their
# claims. It refuses when one of them is the primary.
#
# Passwords: change the root password in a deploy that changes nothing else, and
# while the MariaDB is ready. The operator sets it in the database after the
# Secret has changed. When servers restart in between, because the same deploy
# changes `settings` or the image, the servers and the operator's agents use
# different passwords. The servers then restart again and again, and nothing can
# write. To get out of it:
#   - The database has the new password: delete the pods that are not ready.
#   - The database has the old password: deploy the old one again, and then
#     delete the pods that are not ready.
# A single server restarts once when its root password changes.
#
# The operator does not set a changed replication password in the database. Set
# it yourself on the primary right after the deploy:
#   kubectl exec -it <instance>-<n> -n <namespace> -c mariadb -- \
#     mariadb -uroot -p -e "ALTER USER 'repl'@'%' IDENTIFIED BY '<password>'"
# Until then no replica can be added or filled again, because it logs in with
# the new password.
#
# With a secret whose value Kix cannot see (packages.secret-ref), the
# operator notices a change only at its next look at the object, up to 11
# hours later for the metrics user, unless the Secret has the label
# `k8s.mariadb.com/watch`.
#
# TLS: the operator runs a certificate authority for each MariaDB. The CA is
# valid for three years and a server certificate for three months. Each renewal
# restarts the servers one at a time, about every 60 days, and switches the
# primary. Clients find the CA in the Secret `<instance>-ca-bundle`, key
# `ca.crt`, in this namespace. To use certificates of your own, set
# `extraSpec.tls` (docs/tls.md upstream).
#
# Upgrades: a new patch or minor version of the image restarts the replicas
# first, then switches the primary and restarts the old one. mariadb-upgrade
# runs on the first start with a new version
# (updateStrategy.mariadbAutoUpgradeEnabled). MariaDB does not start with an
# older major.minor version on data a newer one has used, so take a backup
# before the change. A deploy with an older one stops with `[K3398]`. The way
# back is a restore into a new instance. When a
# server needs more than a few minutes to start, pass a longer timeout, such as
# `kix deploy --timeout 20m`. When a deploy runs out of time, the operator
# carries on, and the next deploy waits for it again.
#
# Network policy: with an enforcer, the package opens MariaDB (TCP 3306)
# between the pods of this instance and from the operator, the agent (TCP
# 5555) from the operator, and egress to the Kubernetes API and to the bucket.
# Consumers get egress to the servers through the Service reference.
#
# `out`:
#   out.host           the Service that always leads to the primary.
#   out.readOnlyHost   the Service of the ready replicas, or null with one
#                      server. A replica can be up to `replication.maxLag`
#                      behind.
#   out.port           3306, as a string.
#   out.clusterName    the MariaDB's name, for mariadb-database.
#   out.tls            `required` or `offered`.
#   out.version        the MariaDB version `image.tag` names.
#   out.extraImages    the images the operator runs in the pods.
#
# Alerts, with a prometheus dependency and `metrics.enabled`:
#   MariaDBDown (critical)                 no server answers.
#   MariaDBExporterDown (warning)          the metrics are missing.
#   MariaDBConnectionsHigh (warning)       a server is near max_connections.
#   MariaDBNotReady (warning)              the operator reports the MariaDB as
#                                          not ready, such as when the upload of
#                                          binary logs has stopped. Needs
#                                          kube-state-metrics.
# With several servers:
#   MariaDBNoWritablePrimary (critical)    every server is read-only.
#   MariaDBServerDown (warning)            one server does not answer.
#   MariaDBReplicationBroken (warning)     a replica has stopped.
#   MariaDBReplicationLagHigh (warning)    a replica is behind by more than
#                                          `metrics.maxReplicationLag`.
#   MariaDBSemiSyncOff (warning)           commits wait for no replica.
# With `s3Bucket`, from the series of kube-state-metrics:
#   MariaDBBackupMissing (warning)         the last backup is older than
#                                          `metrics.maxBackupAge`.
#   MariaDBBackupNeverCompleted (warning)  there is no completed backup.
#   MariaDBBackupBehindPrimaryChange (warning)
#                                          the primary changed after the last
#                                          backup started, with an archive of
#                                          binary logs.
# KubePersistentVolumeFillingUp and KubeJobFailed in prometheus-default-rules
# cover a full volume and a failed backup Job.
#
# Escape hatches: `settings`, server variables. `extraSpec`, merged over the
# MariaDB spec. `backup.extraStorage` and `restore.extraStorage`, merged over
# the S3 settings. The fields each refuses are listed on it.
#
# Limits: no access from outside the cluster is covered by the network policy.
# Backups take access keys only. Without `s3Bucket` nothing repairs a replica
# whose data has split from the primary's: delete its claim and pod by hand
# only after you have a backup.
#
# root = the MariaDB.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  name = scope.instanceName;
  ns = scope.namespaceName;

  # The operator names a backup for a replica "<name>-pb-recovery", and its
  # Job adds a dash and a 14-digit time. Kubernetes copies the Job's name into
  # a pod label of at most 63 characters.
  maxNameLength = 63 - builtins.stringLength "-pb-recovery-20260102150405";

  mariadbPort = 3306;
  agentPort = 5555;
  exporterPort = 9104;
  exporterName = "${name}-exporter";
  exporterUser = "metrics_exporter";

  # The mysql user and group of the MariaDB image, and the operator's default.
  uid = 999;

  tcp = port: {
    inherit port;
    protocol = "TCP";
  };

  podSecurity = {
    runAsNonRoot = true;
    runAsUser = uid;
    runAsGroup = uid;
    fsGroup = uid;
    fsGroupChangePolicy = "OnRootMismatch";
    seccompProfile.type = "RuntimeDefault";
  };
  # MariaDB writes its socket and temporary files to the root filesystem.
  containerSecurity = {
    allowPrivilegeEscalation = false;
    capabilities.drop = [ "ALL" ];
  };

  # Convert a Prometheus duration to one Go parses.
  goDuration = d: kix.durations.fromSeconds (kix.durations.toSeconds d);

  # The operator's parser takes five fields and no names such as "@daily"
  # (api/v1alpha1/base_types.go upstream).
  scheduleOk =
    schedule:
    builtins.length (
      builtins.filter builtins.isString (builtins.split "[[:space:]]+" (lib.trim schedule))
    ) == 5;

  # MariaDB reads "-" and "_" alike in a variable's name, and ignores an
  # unknown variable that starts with "loose_".
  canonical =
    key: lib.removePrefix "loose_" (lib.toLower (builtins.replaceStrings [ "-" ] [ "_" ] key));

  # The operator writes these to its own configuration files or sets them
  # while the servers run (pkg/controller/replication/config.go and
  # internal/controller/mariadb_controller_tls.go upstream). A second value
  # would point the servers away from the port, the files, or the role that
  # the operator expects.
  ownedSettings = [
    "bind_address"
    "binlog_storage_engine"
    "datadir"
    "gtid_domain_id"
    "gtid_strict_mode"
    "log_basename"
    "log_bin"
    "log_slave_updates"
    "port"
    "read_only"
    "require_secure_transport"
    "server_id"
    "skip_log_bin"
    "skip_networking"
    "socket"
    "sync_binlog"
    "tls_version"
  ];
  ownedPrefixes = [
    "rpl_semi_sync_"
    "ssl"
  ];
  isOwned =
    key: builtins.elem key ownedSettings || builtins.any (p: lib.hasPrefix p key) ownedPrefixes;

  isReplicated = config: config.replicas > 1;

  # The major.minor version of the image, such as "12.3", or null.
  minorOf =
    version:
    let
      found = if version == null then null else builtins.match "([0-9]+\\.[0-9]+).*" version;
    in
    if found == null then null else builtins.head found;
in
{
  meta = {
    name = "mariadb-cluster";
    description = "MariaDB server, or a primary with replicas, run by mariadb-operator (MariaDB)";
    owner = "platform";
    defaultAliases = [ "mariadb" ];
    lifecycle = "stateful";
  };

  assertions =
    { config, ... }:
    let
      keys = builtins.attrNames config.settings;
      owned = builtins.filter (k: isOwned (canonical k)) keys;
      multiline = builtins.filter (
        k:
        let
          v = config.settings.${k};
        in
        builtins.isString v && lib.hasInfix "\n" v
      ) keys;
      misnamed = builtins.filter (k: builtins.match "[A-Za-z0-9_-]+" k == null) keys;
      list = lib.concatStringsSep ", ";
    in
    [
      {
        assertion = builtins.stringLength name <= maxNameLength;
        message = "The instance name \"${name}\" is ${toString (builtins.stringLength name)} characters. mariadb-operator adds to it when it names backup Jobs, and leaves ${toString maxNameLength} characters for the instance name.";
        fix = "Shorten the instance name to at most ${toString maxNameLength} characters.";
      }
      {
        assertion = builtins.match "[a-z]([-a-z0-9]*[a-z0-9])?" name != null;
        message = "mariadb-operator names a Service \"${name}\" after this instance, and Kubernetes does not accept that name for a Service.";
        fix = "Rename the instance. Use lowercase letters, digits, and dashes, and start with a letter.";
      }
      {
        assertion = minorOf (kix.image.version config.image) != null;
        option = "image.tag";
        message = "image.tag \"${builtins.unsafeDiscardStringContext config.image.tag}\" names no MariaDB version that Kix can read, so mariadb-operator cannot pick the right startup script, and applications cannot check that they support the server.";
        fix = "Use a tag that names the version, such as \"12.3.4\".";
      }
      {
        assertion = scheduleOk config.backup.schedule;
        option = "backup.schedule";
        message = "backup.schedule is \"${config.backup.schedule}\", which is not five cron fields. mariadb-operator does not accept names such as \"@daily\".";
        fix = "Write minute, hour, day of month, month, and day of week, such as \"0 2 * * *\" for 02:00 UTC every day.";
      }
      {
        assertion = owned == [ ];
        option = "settings";
        message = "settings sets ${list owned}, which mariadb-operator or this package sets.";
        fix = "Remove ${list owned} from settings. For TLS use tls.required, and for replication use the replication options.";
      }
      {
        assertion = multiline == [ ] && misnamed == [ ];
        option = "settings";
        message = "settings has an entry that does not fit on one line of my.cnf: ${
          list (lib.unique (misnamed ++ multiline))
        }.";
        fix = "Use only letters, digits, dashes, and underscores in the name, and no line break in the value.";
      }
    ]
    ++ lib.optionals (config.existingData != null) (
      let
        old = config.existingData;
      in
      [
        {
          assertion = config.restore == null;
          option = "existingData";
          message = "existingData and restore are both set. existingData starts from the volume claims of an earlier instance, and restore fills new ones from a backup.";
          fix = "Remove one of them.";
        }
        {
          assertion = old.servers > 1 == isReplicated config && config.replicas <= old.servers;
          option = "existingData.servers";
          message = "existingData says that the earlier instance had ${toString old.servers} servers, and replicas is ${toString config.replicas}. Every server beyond the earlier ones would start without the data, and one server cannot become several.";
          fix =
            if old.servers == 1 then
              "Set replicas to 1. To get several servers, restore a backup into an instance with another name."
            else
              "Set replicas to a number from 2 to ${toString old.servers}. You can add servers once the instance is ready.";
        }
        {
          assertion = old.primary < config.replicas;
          option = "existingData.primary";
          message = "existingData.primary is ${toString old.primary}, and replicas is ${toString config.replicas}, so there is no server with that number. The servers are numbered from 0.";
          fix = "Set replicas to at least ${toString (old.primary + 1)}, or correct existingData.primary.";
        }
      ]
    )
    ++
      map
        (entry: {
          assertion = isReplicated config || entry.value != true;
          option = entry.option;
          message = "${entry.option} is true and replicas is 1. mariadb-operator archives and replays binary logs only for an instance with replicas.";
          fix = "Remove ${entry.option}, or set replicas to 2 or more. An instance that already runs cannot change from one server to several.";
        })
        [
          {
            option = "backup.pointInTimeRecovery";
            value = config.backup.pointInTimeRecovery;
          }
          {
            option = "restore.binaryLogs";
            value = config.restore != null && config.restore.binaryLogs;
          }
        ];

  options = import ./options.nix { inherit lib kix availability; };

  deps.s3Bucket.assertions = kix.contracts.experimental.s3Bucket.assertions;
  deps.restoreBucket.assertions = kix.contracts.experimental.s3Bucket.assertions;

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        mariadbOperator,
        systemPasswords,
        storageClasses ? null,
        prometheus ? null,
        s3Bucket ? null,
        restoreBucket ? null,
        ...
      }:
      let
        operator =
          if mariadbOperator.out ? operandSelectors then
            mariadbOperator.out
          else
            scope.fail {
              dependency = "mariadbOperator";
              message = "The mariadbOperator dependency is not a mariadb-operator instance (for example, because it uses kix.mkImport), so Kix cannot create the MariaDB resource.";
              fix = "Set deps.mariadbOperator = ref.<namespace>.<instance> to a packages.experimental.mariadb-operator instance.";
            };
        operatorScope = scope.forService mariadbOperator;
        instanceOf = dep: "${dep._meta.namespaceName or "?"}/${dep._meta.instanceName or "?"}";

        replicated = isReplicated config;
        metricsOn = config.metrics.enabled && prometheus != null;

        serverSelector = operator.operandSelectors.cluster name;
        # Every pod the operator runs for this instance has these labels: the
        # servers, and the Jobs that back up, restore, and replay. The Jobs do
        # not all have the servers' own labels, which the Services select.
        dataLabels = {
          "app.kubernetes.io/part-of" = name;
          "app.kubernetes.io/component" = "mariadb";
        };

        passwords = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "systemPasswords";
          dep = systemPasswords;
          keys = [
            "root-password"
          ]
          ++ lib.optional replicated "replication-password"
          ++ lib.optional metricsOn "metrics-password";
        };
        passwordRef = key: {
          inherit (passwords.out) name;
          inherit key;
        };
        # A changed annotation makes the operator read the passwords again.
        passwordAnnotations = lib.filterAttrs (_: v: v != null) {
          "checksum/system-passwords" = passwords.out.contentHash or null;
        };

        version = kix.image.version config.image;
        minor = minorOf version;
        image =
          if builtins.elem minor operator.serverVersions then
            kix.image.ref config.image
          else
            scope.fail {
              option = "image.tag";
              message = "image.tag \"${builtins.unsafeDiscardStringContext config.image.tag}\" is MariaDB ${minor}. The mariadb-operator instance ${instanceOf mariadbOperator} (${operator.release}) supports only ${lib.concatStringsSep ", " operator.serverVersions}. It would start this server with the startup script of another version.";
              fix = "Set image.tag and image.digest to a release of one of those versions.";
            };

        storageClass =
          if config.storage.storageClass != null then
            config.storage.storageClass
          else if storageClasses != null then
            storageClasses.out.storageClassName
          else
            null;

        bk = config.backup;
        backupOn = s3Bucket != null;
        prefix = if bk.prefix != null then bk.prefix else "${ns}/${name}";
        archiveOn =
          backupOn && (if bk.pointInTimeRecovery != null then bk.pointInTimeRecovery else replicated);
        recoverOn = backupOn && replicated && config.replication.recoverReplicas;

        existing = config.existingData;
        # The operator remembers in the MariaDB's status that its path was
        # empty when it began to archive. A new MariaDB refuses a path with logs
        # (pkg/binlog/archiver.go upstream).
        _existingDataCheck =
          if existing != null && archiveOn && bk.prefix == null then
            scope.fail {
              option = "backup.prefix";
              message = "existingData is set and backup.prefix is not, so this instance would archive binary logs to ${prefix}/binlogs, where the earlier instance of this name put its own. The operator refuses to archive to a path that holds logs.";
              fix = "Set backup.prefix to a new path, such as \"${prefix}-2\".";
            }
          else
            null;

        # The operator makes one claim from this for each backup object, and one
        # for a restore.
        staging = bk.stagingVolume;
        stagingStorage = lib.optionalAttrs (staging != null) {
          stagingStorage.persistentVolumeClaim = {
            accessModes = [ "ReadWriteOnce" ];
            resources.requests.storage = toString staging.size;
          }
          // (
            let
              class = if staging.storageClass != null then staging.storageClass else storageClass;
            in
            lib.optionalAttrs (class != null) { storageClassName = class; }
          );
        };

        rs = config.restore;
        restoreOn = rs != null;
        restoreFrom = if restoreBucket != null then restoreBucket else s3Bucket;
        replayOn = restoreOn && rs.binaryLogs;
        sameBucket =
          restoreOn
          && backupOn
          && restoreFrom.out.url == s3Bucket.out.url
          && restoreFrom.out.bucket == s3Bucket.out.bucket;

        _restoreCheck =
          if restoreOn && restoreFrom == null then
            scope.fail {
              option = "restore";
              message = "restore is set, and this instance has neither a restoreBucket nor an s3Bucket dependency, so there is no bucket to restore from.";
              fix = "Set deps.restoreBucket = ref.<namespace>.<instance> to the bucket that holds the backups. If the new instance keeps its own backups in the same bucket, set deps.s3Bucket instead.";
            }
          else if sameBucket && rs.prefix == prefix then
            scope.fail {
              option = "restore.prefix";
              message = "restore.prefix is \"${rs.prefix}\", which is also where this instance writes its own backups. The operator refuses to archive binary logs next to those of another MariaDB.";
              fix = "Set backup.prefix to a new path, such as \"${prefix}-2\".";
            }
          else if !restoreOn && restoreBucket != null then
            scope.fail {
              option = "restore";
              message = "The restoreBucket dependency is the instance ${instanceOf restoreBucket}, and restore is null, so nothing reads that bucket.";
              fix = "To restore from it, set restore.prefix. Otherwise remove deps.restoreBucket.";
            }
          # The operator writes to the new primary before the replay, which then
          # uses the same GTIDs again. The replicas stop there (error 1950).
          else if replayOn && !recoverOn then
            scope.fail {
              option = "restore.binaryLogs";
              message = "restore.binaryLogs is true, and mariadb-operator cannot fill a replica again here, because ${
                if backupOn then
                  "replication.recoverReplicas is false"
                else
                  "the instance has no s3Bucket dependency"
              }. The replicas stop while the binary logs are replayed, so only the primary would have all the data.";
              fix =
                if backupOn then
                  "Set replication.recoverReplicas to true, at least until the instance is ready."
                else
                  "Set deps.s3Bucket = ref.<namespace>.<instance> to a bucket for the backups of this instance.";
            }
          else
            null;

        _bucketCheck =
          let
            out = s3Bucket.out;
            allowed = out.permissions or { };
            denied = builtins.filter (p: !(allowed.${p} or true)) [
              "read"
              "write"
            ];
            expiry = out.expireAfterDays or null;
          in
          if !backupOn then
            null
          else if denied != [ ] then
            scope.fail {
              dependency = "s3Bucket";
              message = "The key of the bucket ${instanceOf s3Bucket} may not ${lib.concatStringsSep " or " denied} objects. MariaDB backups are written, listed, and deleted in this bucket.";
              fix = "Give the key read and write permission on the bucket, or set deps.s3Bucket to a bucket whose key has both.";
            }
          else if expiry != null && expiry * 86400 < kix.durations.toSeconds bk.retention then
            scope.fail {
              dependency = "s3Bucket";
              message = "The bucket ${instanceOf s3Bucket} deletes every object after ${toString expiry} days, and backup.retention is ${bk.retention}. The bucket would delete backups, and the binary logs that belong to them, before their time.";
              fix = "Set backup.retention to ${toString expiry}d or less, or let the bucket keep objects for longer.";
            }
          else
            null;

        # The replay passes a GTID to mariadb-binlog --start-position, which
        # MariaDB 10.8 added (docs/pitr.md upstream).
        _binaryLogCheck =
          if (archiveOn || replayOn) && lib.versionOlder minor "10.8" then
            let
              option = if archiveOn then "backup.pointInTimeRecovery" else "restore.binaryLogs";
            in
            scope.fail {
              inherit option;
              message = "image.tag \"${builtins.unsafeDiscardStringContext config.image.tag}\" is MariaDB ${minor}, and ${option} is on. MariaDB can replay archived binary logs from version 10.8, so a restore of this instance to a moment between two backups would fail.";
              fix = "Use an image of MariaDB 10.11 or later, or set ${option} to false.";
            }
          else
            null;

        # Return what the operator and the network policy need to know about
        # the bucket "dep", taken as the dependency "arg".
        storeOf =
          arg: option: extra: dep:
          let
            inherit (dep.out) url credentials;
            parsed = kix.endpoints.parseUrl url;
            secretNamespace =
              credentials.rawManifest.metadata.namespace or credentials._meta.namespaceName or ns;
            secretName =
              if builtins.unsafeDiscardStringContext secretNamespace == ns then
                credentials.out.name
              else
                scope.fail {
                  dependency = arg;
                  message = "The key of the bucket ${instanceOf dep} is in the Secret ${credentials.out.name} in namespace ${secretNamespace}. MariaDB's backup Jobs run in namespace ${ns} and can read only Secrets there.";
                  fix = "Set deps.${arg} to a bucket instance in namespace ${ns}. For a kix.mkImport, set out.credentials to a secret or secret-ref instance in namespace ${ns}.";
                };
          in
          {
            # The port of a store outside the cluster. Null for one inside,
            # whose policies Kix derives from the address in the objects.
            worldPort =
              if !kix.endpoints.isClusterHost clusterConfig.clusterDomain parsed.host then
                parsed.port
              else if builtins.hasContext url || !kix.endpoints.egressEnforced scope then
                null
              else
                scope.fail {
                  dependency = arg;
                  message = "deps.${arg} has url \"${url}\", a host inside the cluster that no Kix instance provides. This cluster blocks outgoing traffic that no network policy allows, and Kix cannot write a policy for a host it does not run.";
                  fix = "Set deps.${arg} to a bucket instance that Kix manages, such as a packages.experimental.garage-bucket instance. For a store outside the cluster, set out.url of the kix.mkImport to its address there.";
                };
            # Return "storage.s3" for the objects below "path".
            s3 =
              path:
              kix.mergeGuarded
                {
                  inherit scope option;
                  locked =
                    map
                      (path: {
                        inherit path;
                        use = "deps.${arg}";
                      })
                      [
                        [ "bucket" ]
                        [ "endpoint" ]
                        [ "region" ]
                        [ "accessKeyIdSecretKeyRef" ]
                        [ "secretAccessKeySecretKeyRef" ]
                        [
                          "tls"
                          "enabled"
                        ]
                      ]
                    ++ [
                      {
                        path = [ "prefix" ];
                        use =
                          if arg == "s3Bucket" && option == "backup.extraStorage" then "backup.prefix" else "restore.prefix";
                      }
                    ];
                }
                {
                  inherit (dep.out) bucket region;
                  prefix = path;
                  # The operator takes host:port here, and the scheme in
                  # "tls.enabled".
                  endpoint = lib.removePrefix "http://" (lib.removePrefix "https://" url);
                  accessKeyIdSecretKeyRef = {
                    name = secretName;
                    key = "accessKeyId";
                  };
                  secretAccessKeySecretKeyRef = {
                    name = secretName;
                    key = "secretAccessKey";
                  };
                  tls.enabled = parsed.scheme == "https";
                }
                extra;
          };
        backupStore = storeOf "s3Bucket" "backup.extraStorage" bk.extraStorage s3Bucket;
        restoreStore = storeOf (
          if restoreBucket != null then "restoreBucket" else "s3Bucket"
        ) "restore.extraStorage" rs.extraStorage restoreFrom;

        # What every PhysicalBackup of this instance has in common.
        backupSpec = {
          # Without its context: the MariaDB names these objects too, and the
          # ones it names are applied before it.
          mariaDbRef = {
            inherit name;
            # Backups run while a replica is missing.
            waitForIt = false;
          };
          target = "PreferReplica";
          podMetadata.labels = dataLabels;
          inherit (bk) resources;
          securityContext = containerSecurity;
          podSecurityContext = podSecurity;
          timeout = goDuration bk.timeout;
          backoffLimit = 5;
        }
        // stagingStorage;
        # Every backup object here has a schedule, and is ready as soon as it
        # exists. The kind's rule waits for a backup to complete, which a
        # suspended schedule never does. The alerts report a backup that fails
        # or does not run.
        mkBackup =
          args:
          scope.mkCR operator.crds.PhysicalBackup (
            {
              readiness = {
                path = "/spec/mariaDbRef/name";
                equals = name;
                observedGeneration = false;
              };
            }
            // args
          );

        halfOfMemory =
          let
            memory = config.resources.limits.memory or config.resources.requests.memory or null;
          in
          if memory == null then null else kix.parseQuantity "memory" memory / 2;

        settings =
          lib.optionalAttrs (halfOfMemory != null) { innodb_buffer_pool_size = halfOfMemory; }
          // lib.optionalAttrs (replicated || backupOn) {
            # MariaDB keeps binary logs forever by default. A replica that is
            # down for longer than this must be filled again.
            binlog_expire_logs_seconds = 604800;
            max_binlog_size = 268435456;
          }
          # The operator turns the binary log on for replicas only. A backup
          # taken without one records no position, and several servers cannot
          # be restored from it.
          // lib.optionalAttrs (!replicated && backupOn) { log_bin = "${name}-bin"; }
          // lib.optionalAttrs replicated {
            # Every server records in its own binary log what it has applied.
            # See gtidStrictMode below.
            log_slave_updates = true;
            # A replica notices a dead node after half to all of this time. It
            # then stops being ready, so the operator cannot promote it, and
            # does not stop replication until its attempt to connect has run
            # out as well. Half of it must be longer than the 40 to 50 seconds
            # in which Kubernetes notices the node.
            slave_net_timeout = 120;
          }
          // lib.mapAttrs' (k: v: lib.nameValuePair (canonical k) v) config.settings;
        settingText =
          v:
          if v == true then
            "ON"
          else if v == false then
            "OFF"
          else
            toString v;
        myCnf =
          "[mariadb]\n" + lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${settingText v}\n") settings);

        spread = lib.optionals replicated (
          kix.availability.spreadConstraints {
            level = availability;
            selector = serverSelector;
            topology = clusterConfig.cluster.topology;
          }
        );
        separated = builtins.filter (c: c.whenUnsatisfiable or null == "DoNotSchedule") spread;

        spec =
          kix.mergeGuarded
            {
              inherit scope;
              locked = [
                {
                  path = [ "replicas" ];
                  use = "replicas";
                }
                {
                  path = [ "image" ];
                  use = "image";
                }
                {
                  path = [ "resources" ];
                  use = "resources";
                }
                {
                  path = [ "myCnf" ];
                  use = "settings";
                }
                {
                  path = [ "myCnfConfigMapKeyRef" ];
                  use = "settings";
                }
                {
                  path = [
                    "storage"
                    "size"
                  ];
                  use = "storage.size";
                }
                {
                  path = [
                    "storage"
                    "storageClassName"
                  ];
                  use = "storage.storageClass";
                }
                [
                  "storage"
                  "volumeClaimTemplate"
                ]
                [
                  "storage"
                  "ephemeral"
                ]
                # Its Delete values remove the volumes with the MariaDB.
                [
                  "storage"
                  "pvcRetentionPolicy"
                ]
                {
                  path = [ "rootPasswordSecretKeyRef" ];
                  use = "deps.systemPasswords";
                }
                [ "rootEmptyPassword" ]
                {
                  path = [
                    "tls"
                    "required"
                  ];
                  use = "tls.required";
                }
                [
                  "tls"
                  "enabled"
                ]
                {
                  path = [
                    "replication"
                    "enabled"
                  ];
                  use = "replicas";
                }
                # The operator moves this to the server it promotes.
                {
                  path = [
                    "replication"
                    "primary"
                    "podIndex"
                  ];
                  use = "existingData.primary when you create the instance";
                }
                {
                  path = [
                    "replication"
                    "replica"
                    "replPasswordSecretKeyRef"
                  ];
                  use = "deps.systemPasswords";
                }
                {
                  path = [
                    "replication"
                    "replica"
                    "maxLagSeconds"
                  ];
                  use = "replication.maxLag";
                }
                {
                  path = [
                    "replication"
                    "replica"
                    "recovery"
                  ];
                  use = "replication.recoverReplicas";
                }
                [
                  "replication"
                  "replica"
                  "bootstrapFrom"
                ]
                # Belongs together with log_slave_updates.
                [
                  "replication"
                  "gtidStrictMode"
                ]
                {
                  path = [
                    "replication"
                    "semiSyncAckTimeout"
                  ];
                  use = "replication.acknowledgementTimeout";
                }
                # The network policy opens the operator's default ports.
                [
                  "replication"
                  "agent"
                  "port"
                ]
                [
                  "replication"
                  "agent"
                  "image"
                ]
                [
                  "replication"
                  "initContainer"
                  "image"
                ]
                [ "port" ]
                [
                  "podMetadata"
                  "labels"
                ]
                {
                  path = [ "bootstrapFrom" ];
                  use = "restore";
                }
                {
                  path = [ "pointInTimeRecoveryRef" ];
                  use = "backup.pointInTimeRecovery";
                }
                {
                  path = [ "metrics" ];
                  use = "metrics";
                }
                [ "galera" ]
                [ "maxScaleRef" ]
                [ "multiCluster" ]
                [ "suspend" ]
                [ "database" ]
                [ "username" ]
                [ "passwordSecretKeyRef" ]
                [ "passwordHashSecretKeyRef" ]
                [ "passwordPlugin" ]
              ];
            }
            (
              {
                inherit image myCnf;
                inherit (config) replicas resources;
                rootPasswordSecretKeyRef = passwordRef "root-password";
                port = mariadbPort;
                storage = {
                  size = toString config.storage.size;
                }
                // lib.optionalAttrs (storageClass != null) { storageClassName = storageClass; };
                tls = {
                  enabled = true;
                  inherit (config.tls) required;
                };
                podMetadata.labels = dataLabels;
                podSecurityContext = podSecurity;
                securityContext = containerSecurity;
                updateStrategy = {
                  # The operator fills in this default only when the whole
                  # struct is empty.
                  type = "ReplicasFirstPrimaryLast";
                  mariadbAutoUpgradeEnabled = true;
                  # The package names the images of the agent and the init
                  # container itself.
                  autoUpdateDataPlane = false;
                };
              }
              // lib.optionalAttrs (config.image.pullPolicy != null) {
                imagePullPolicy = config.image.pullPolicy;
              }
              // lib.optionalAttrs replicated {
                podDisruptionBudget.maxUnavailable = 1;
                replication = {
                  enabled = true;
                  primary = {
                    autoFailover = true;
                  }
                  // lib.optionalAttrs (existing != null) { podIndex = existing.primary; };
                  # When the primary is lost, the operator clears the position
                  # of every other replica (configureReplicaOpts in
                  # pkg/controller/replication/switchover.go upstream), which
                  # then reads the new primary's binary log from the beginning.
                  # It recreates the tables but skips what it wrote itself as
                  # an earlier primary, so rows go missing with no error. With
                  # strict mode and log_slave_updates, the replica knows what
                  # it has applied and stops at the first old transaction.
                  gtidStrictMode = true;
                  semiSyncEnabled = true;
                  semiSyncWaitPoint = "AfterSync";
                  semiSyncAckTimeout = goDuration config.replication.acknowledgementTimeout;
                  semiSyncBootAsReplica = true;
                  # MariaDB's default of 0 leaves the write to the operating
                  # system. After a power loss, the primary could then lack
                  # transactions that its replicas have.
                  syncBinlog = 1;
                  replica = {
                    replPasswordSecretKeyRef = passwordRef "replication-password";
                    maxLagSeconds = kix.durations.toSeconds config.replication.maxLag;
                  }
                  // lib.optionalAttrs backupOn {
                    bootstrapFrom.physicalBackupTemplateRef.name = self.replicaSeed.out.name;
                  }
                  // lib.optionalAttrs recoverOn { recovery.enabled = true; };
                  agent = {
                    inherit (operator) image;
                    port = agentPort;
                    resources = {
                      requests = {
                        cpu = "20m";
                        memory = "64Mi";
                      };
                      limits = {
                        cpu = "1";
                        memory = "256Mi";
                      };
                    };
                    securityContext = containerSecurity;
                  };
                  initContainer = {
                    inherit (operator) image;
                    resources = {
                      requests = {
                        cpu = "20m";
                        memory = "32Mi";
                      };
                      limits = {
                        cpu = "500m";
                        memory = "128Mi";
                      };
                    };
                    securityContext = containerSecurity;
                  };
                };
              }
              // lib.optionalAttrs (spread != [ ]) { topologySpreadConstraints = spread; }
              # The Jobs that fill a volume get the servers' affinity and not
              # their spread constraints. Without this, two volumes can land in
              # one zone, where the second server can never run.
              // lib.optionalAttrs (separated != [ ]) {
                affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = map (c: {
                  inherit (c) topologyKey labelSelector;
                }) separated;
              }
              // lib.optionalAttrs archiveOn { pointInTimeRecoveryRef.name = self.archive.out.name; }
              // lib.optionalAttrs restoreOn {
                bootstrapFrom =
                  (
                    if replayOn then
                      { pointInTimeRecoveryRef.name = self.restoreArchive.out.name; }
                    else
                      {
                        s3 = restoreStore.s3 "${rs.prefix}/backups";
                        backupContentType = "Physical";
                      }
                  )
                  // {
                    restoreJob = { inherit (bk) resources; };
                  }
                  // stagingStorage
                  // lib.optionalAttrs (rs.targetTime != null) { targetRecoveryTime = rs.targetTime; };
              }
            )
            config.extraSpec;

        placementProblems = kix.availability.operandProblems {
          level = availability;
          what = "The MariaDB \"${name}\"";
          option = "extraSpec";
          inherit (config) replicas;
          podSpec = {
            topologySpreadConstraints = spec.topologySpreadConstraints or [ ];
          }
          // lib.optionalAttrs (spec ? affinity) { inherit (spec) affinity; };
          podLabels = serverSelector;
          namespace = ns;
          topology = clusterConfig.cluster.topology;
          zones = clusterConfig.cluster.capabilities.availabilityZones or null;
        };

        # Read only when the scope has an enforcer (kix.operandPolicy).
        netpol = scope.networkPolicyEnforcer.netpol;
        mariadbPorts = [ (tcp mariadbPort) ];
        operatorPorts = mariadbPorts ++ lib.optional replicated (tcp agentPort);
        worldRules =
          ports:
          (netpol.translateIntentRules {
            intents.store.egress = [
              {
                to = "world";
                ports = map tcp (lib.unique ports);
              }
            ];
          }).egressRules;
        notNull = builtins.filter (v: v != null);
        # The replay of binary logs reads the bucket's index from the operator's
        # own pod (internal/controller/mariadb_controller_pitr.go upstream).
        operatorStorePorts = notNull (lib.optional replayOn restoreStore.worldPort);
        serverStorePorts = notNull (
          lib.optional backupOn backupStore.worldPort ++ lib.optional restoreOn restoreStore.worldPort
        );

        writeService = if replicated then "${name}-primary" else name;
        serverHost = i: "${name}-${toString i}.${self.internalService.out.fqdn}:${toString mariadbPort}";

        # The operator's Services select the servers by the name "mariadb" and
        # the instance alone. An exporter with the instance's own labels would
        # receive their connections when the instance is called "mariadb".
        exporterLabels = scope.selectorLabels // {
          "app.kubernetes.io/name" = "mysqld-exporter";
          "app.kubernetes.io/component" = "exporter";
        };
        caMountPath = "/etc/mysqld-exporter/ca";
      in
      {
        # Fills new and broken replicas. The operator copies it to an object
        # of its own each time, and the schedule of this one never runs.
        replicaSeed =
          if backupOn && replicated then
            mkBackup {
              name = "${name}-replica-seed";
              spec = backupSpec // {
                schedule.suspend = true;
                compression = "gzip";
                # A copy is used once. The operator deletes older ones after
                # the next.
                maxRetention = "24h";
                storage.s3 = backupStore.s3 "${prefix}/replicas";
              };
            }
          else
            null;

        archive =
          if archiveOn then
            scope.mkCR operator.crds.PointInTimeRecovery {
              name = "${name}-binlogs";
              # The agent beside the primary uploads the logs.
              factBehavior = {
                endpoint = "terminate";
                podSelector = dataLabels;
              };
              spec = {
                # Without its context: the backup is applied after the MariaDB,
                # which waits for this object.
                physicalBackupRef.name = "${name}-backup";
                compression = "gzip";
                storage.s3 = backupStore.s3 "${prefix}/binlogs";
              };
            }
          else
            null;

        # The operator reads the backups to restore through these two objects.
        # The backup's schedule never runs.
        restoreBackup =
          if replayOn then
            mkBackup {
              name = "${name}-restore-backup";
              spec = backupSpec // {
                schedule.suspend = true;
                storage.s3 = restoreStore.s3 "${rs.prefix}/backups";
              };
            }
          else
            null;
        restoreArchive =
          if replayOn then
            scope.mkCR operator.crds.PointInTimeRecovery {
              name = "${name}-restore-binlogs";
              # The operator reads the index. The Job that replays the logs has
              # the same address from restoreBackup.
              factBehavior = {
                endpoint = "terminate";
                podSelector = operator.podSelector;
                podNamespace = operatorScope.namespaceName;
              };
              spec = {
                physicalBackupRef.name = self.restoreBackup.out.name;
                compression = "gzip";
                # With a target time, stop when the logs do not reach it. The
                # operator would otherwise restore less and report success.
                strictMode = rs.targetTime != null;
                storage.s3 = restoreStore.s3 "${rs.prefix}/binlogs";
              };
            }
          else
            null;

        cluster = builtins.seq _restoreCheck (
          builtins.seq (builtins.seq _bucketCheck (builtins.seq _binaryLogCheck _existingDataCheck)) (
            if placementProblems != [ ] then
              scope.fail placementProblems
            else
              scope.mkCR operator.crds.MariaDB {
                inherit name spec;
                # MariaDB may change its data files and system tables in a new
                # major or minor version ("Downgrading MariaDB" in its docs).
                dataVersion = minor;
                factBehavior = {
                  endpoint = "terminate";
                  podSelector = dataLabels;
                };
                annotations =
                  passwordAnnotations
                  // lib.optionalAttrs (existing != null) {
                    # The admission policy of mariadb-operator lets a MariaDB
                    # with this annotation take over volume claims.
                    ${operator.existingDataAnnotation} =
                      "server ${toString existing.primary} of ${toString existing.servers}";
                  };
                # Kix gives the primary only when it creates the MariaDB. The
                # operator, or a switch by hand, owns the field after that.
                ownership.cede = lib.optionals (existing != null && replicated) [
                  "spec.replication.primary.podIndex"
                ];
              }
          )
        );

        # Applied after the MariaDB, so that the first backup, which starts at
        # once, finds it running.
        backup =
          if backupOn then
            mkBackup {
              name = "${name}-backup";
              requires = [ self.cluster ];
              spec = backupSpec // {
                schedule = {
                  cron = bk.schedule;
                  suspend = false;
                  immediate = true;
                };
                inherit (bk) compression;
                maxRetention = goDuration bk.retention;
                storage.s3 = backupStore.s3 "${prefix}/backups";
              };
            }
          else
            null;

        # The operator moves the primary Service to the server it promotes.
        service = scope.mkServiceRef {
          name = writeService;
          selector = serverSelector;
          ports = mariadbPorts;
          requires = [ self.cluster ];
        };
        replicaService =
          if replicated then
            scope.mkServiceRef {
              name = "${name}-secondary";
              selector = serverSelector;
              ports = mariadbPorts;
              requires = [ self.cluster ];
            }
          else
            null;
        # Gives each server a DNS name.
        internalService = scope.mkServiceRef {
          name = "${name}-internal";
          selector = serverSelector;
          ports = mariadbPorts;
          requires = [ self.cluster ];
        };

        operandEgress = kix.operandPolicy {
          inherit scope;
          name = "${name}-operand-egress";
          operandOf = self.cluster;
          selector = dataLabels;
          egress = [
            netpol.dnsEgressRule
            (netpol.mkServiceEgressRule {
              selector = serverSelector;
              namespace = ns;
              sourceNamespace = ns;
              ports = mariadbPorts;
            })
          ]
          # The agent asks the API server who calls it, and records the archived
          # logs on the MariaDB. A backup Job records its position on the
          # PhysicalBackup.
          ++ lib.optional replicated netpol.apiServerEgressRule
          ++ lib.optionals (serverStorePorts != [ ]) (worldRules serverStorePorts);
        };
        operandIngress = kix.operandPolicy {
          inherit scope;
          name = "${name}-operand-ingress";
          operandOf = self.cluster;
          selector = dataLabels;
          ingress = [
            (netpol.mkCallerIngressRule {
              callerSelector = dataLabels;
              callerNamespace = ns;
              ports = mariadbPorts;
            })
            (netpol.mkCallerIngressRule {
              callerSelector = operator.podSelector;
              callerNamespace = operatorScope.namespaceName;
              ports = operatorPorts;
            })
          ]
          ++ lib.optional metricsOn (
            netpol.mkCallerIngressRule {
              callerSelector = exporterLabels;
              callerNamespace = ns;
              ports = mariadbPorts;
            }
          );
        };
        # Prometheus names the server to scrape in its request, so no address in
        # the exporter's pod tells Kix about this connection.
        exporterEgress =
          if metricsOn then
            kix.operandPolicy {
              inherit scope;
              name = "${exporterName}-egress";
              operandOf = null;
              selector = exporterLabels;
              egress = [
                netpol.dnsEgressRule
                (netpol.mkServiceEgressRule {
                  selector = serverSelector;
                  namespace = ns;
                  sourceNamespace = ns;
                  ports = mariadbPorts;
                })
              ];
            }
          else
            null;
        # The operator sets up replication and users over MariaDB's own
        # protocol, and asks the agent for the position of each server.
        operatorEgress = kix.operandPolicy {
          scope = operatorScope;
          name = "${ns}-${name}-operator-egress";
          operandOf = null;
          selector = operator.podSelector;
          egress = [
            (netpol.mkServiceEgressRule {
              selector = serverSelector;
              namespace = ns;
              sourceNamespace = operatorScope.namespaceName;
              ports = operatorPorts;
            })
          ]
          ++ lib.optionals (operatorStorePorts != [ ]) (worldRules operatorStorePorts);
        };

        metricsUser =
          if metricsOn then
            scope.mkCR operator.crds.User {
              name = exporterName;
              annotations = passwordAnnotations;
              spec = {
                mariaDbRef.name = self.cluster.out.name;
                name = exporterUser;
                host = "%";
                passwordSecretKeyRef = passwordRef "metrics-password";
                # The exporter opens one connection to a server for each
                # scrape.
                maxUserConnections = 3;
              };
            }
          else
            null;
        # The exporter's default collectors read the server's status and
        # variables, SHOW ALL SLAVES STATUS, and InnoDB's compression tables.
        # With archived binary logs it also runs SHOW BINARY LOGS.
        # Upstream's own exporter also gets SELECT on every table, which would
        # let the metrics password read all application data.
        metricsGrant =
          if metricsOn then
            scope.mkCR operator.crds.Grant {
              name = exporterName;
              requires = [ self.metricsUser ];
              spec = {
                mariaDbRef.name = self.cluster.out.name;
                username = exporterUser;
                host = "%";
                database = "*";
                table = "*";
                privileges = [
                  "PROCESS"
                  "SLAVE MONITOR"
                ]
                ++ lib.optional archiveOn "BINLOG MONITOR";
              };
            }
          else
            null;

        exporterConfig =
          if metricsOn then
            scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = exporterName;
              # The exporter takes the password from its environment.
              data."my.cnf" = ''
                [client]
                user=${exporterUser}
                ssl-ca=${caMountPath}/ca.crt
              '';
            }
          else
            null;

        exporter =
          if metricsOn then
            {
              name = exporterName;
              # Prometheus scrapes each server through the exporter, so a
              # second replica would report every series twice.
              availability = {
                max = "none";
                reason = "each scrape of a MariaDB server goes through the exporter, so a second replica would only repeat every series";
              };
              requires = [ self.metricsGrant ];
              spec = {
                replicas = 1;
                selector.matchLabels = exporterLabels;
                template = {
                  metadata = {
                    labels = exporterLabels;
                    annotations = passwordAnnotations // {
                      "checksum/config" = self.exporterConfig.out.contentHash;
                    };
                  };
                  spec = {
                    automountServiceAccountToken = false;
                    enableServiceLinks = false;
                    terminationGracePeriodSeconds = 30;
                    securityContext = {
                      runAsNonRoot = true;
                      runAsUser = 65534;
                      runAsGroup = 65534;
                      seccompProfile.type = "RuntimeDefault";
                    };
                    containers = [
                      (
                        {
                          name = "exporter";
                          image = kix.image.ref config.metrics.image;
                          args = [
                            "--config.my-cnf=/etc/mysqld-exporter/my.cnf"
                            "--web.listen-address=:${toString exporterPort}"
                          ]
                          ++ lib.optional archiveOn "--collect.binlog_size";
                          env = kix.mkEnvVars {
                            MYSQLD_EXPORTER_PASSWORD = passwords.out.keyRef "metrics-password";
                          };
                          ports = [ (kix.port "metrics" exporterPort) ];
                          # "/" answers without asking MariaDB, so a MariaDB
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
                          securityContext = containerSecurity // {
                            readOnlyRootFilesystem = true;
                          };
                          # The exporter reads the CA at every scrape, so a
                          # renewed CA needs no restart.
                          volumeMounts = [
                            {
                              name = "ca";
                              mountPath = caMountPath;
                              readOnly = true;
                            }
                          ];
                        }
                        // lib.optionalAttrs (config.metrics.image.pullPolicy != null) {
                          imagePullPolicy = config.metrics.image.pullPolicy;
                        }
                      )
                    ];
                    volumes = [
                      {
                        name = "ca";
                        secret.secretName = kix.untrackedRef {
                          name = "${name}-ca-bundle";
                          by = self.cluster;
                        };
                      }
                    ];
                  };
                };
              };
            }
            |> kix.withMounts [
              (kix.mount.configMap self.exporterConfig {
                name = "config";
                mountPath = "/etc/mysqld-exporter/my.cnf";
                subPath = "my.cnf";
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
                  i:
                  let
                    host = builtins.unsafeDiscardStringContext (serverHost i);
                  in
                  {
                    port = "metrics";
                    path = "/probe";
                    params.target = [ host ];
                    # Name the server, since the scraped address is the
                    # exporter's.
                    relabelings = [
                      {
                        targetLabel = "instance";
                        replacement = "${name}-${toString i}";
                      }
                    ];
                  }
                  // lib.optionalAttrs (config.metrics.interval != null) { inherit (config.metrics) interval; }
                ) (lib.range 0 (config.replicas - 1));
              };
            }
          else
            null;

        root = {
          resource = self.cluster;
          requires = [
            self.service
          ]
          ++ notNull [
            self.replicaService
            self.operandEgress
            self.operandIngress
            self.operatorEgress
            self.exporterEgress
          ];
          out = {
            host = self.service.out.fqdn;
            readOnlyHost = if replicated then self.replicaService.out.fqdn else null;
            port = toString mariadbPort;
            clusterName = self.cluster.out.name;
            tls = if config.tls.required then "required" else "offered";
            extraImages = [ image ];
            inherit version;
          };
        };
      }
    )

    ./alerts.nix
  ];
}
