# PrometheusRule alerts for the mariadb-cluster package. The server series come
# from the exporter, one scrape per server, so `instance` is the server's pod.
# The backup series come from kube-state-metrics, because neither the server nor
# the operator reports when a backup completed. So does the ready condition of
# the MariaDB, which the operator reports only in the object's status.
{
  config,
  scope,
  lib,
  kix,
  prometheus ? null,
  s3Bucket ? null,
  ...
}@args:
let
  name = scope.instanceName;
  ns = scope.namespaceName;
  sel = ''namespace="${ns}",job="${name}-exporter"'';
  server = "MariaDB ${ns}/${name}";
  status = "kubectl describe mariadb ${name} -n ${ns}";
  lag = config.metrics.maxReplicationLag;
  replicated = config.replicas > 1;
  # The exporter names a column of SHOW REPLICA STATUS in lower case, and adds
  # labels for the connection that a switch of the primary changes.
  replica = column: "max by (namespace, job, instance) (mysql_slave_status_${column}{${sel}})";

  schedule = config.backup.schedule;
  backupAge =
    if config.metrics.maxBackupAge != null then
      config.metrics.maxBackupAge
    else
      let
        derived = kix.schedules.staleAfter schedule;
      in
      if derived != null then
        derived
      else
        scope.fail {
          option = "metrics.maxBackupAge";
          message = "Kix cannot work out from backup.schedule \"${schedule}\" how often backups run, so the alert MariaDBBackupMissing has no threshold.";
          fix = "Set metrics.maxBackupAge to twice the longest gap between two runs plus the time a backup takes, such as \"63d\" for a monthly schedule.";
        };
  # The operator names a backup's Job after the PhysicalBackup and the time.
  jobs = ''namespace="${ns}",job_name=~"${name}-backup-[0-9]+"'';
  # Whether the binary logs are archived, as default.nix decides it.
  archiving =
    s3Bucket != null
    && (
      if config.backup.pointInTimeRecovery != null then config.backup.pointInTimeRecovery else replicated
    );
  writable = "mysql_global_variables_read_only{${sel}} == 0";
  logNumber = "mysql_binlog_file_number{${sel}} and on (namespace, job, instance) (${writable})";
  physicalBackup = "${name}-backup";
  backupStatus = "kubectl describe physicalbackup ${physicalBackup} -n ${ns}";
in
kix.alerts {
  alerts = {
    MariaDBDown = {
      expr = "max by (namespace, job) (mysql_up{${sel}}) == 0";
      "for" = "5m";
      severity = "critical";
      summary = "No MariaDB server answers.";
      description = "No server of ${server} has answered the metrics exporter for 5 minutes, so applications probably cannot connect either. Check ${status} and the logs of the pods ${name}-0 and up.";
    };
    MariaDBExporterDown = {
      expr = "absent(mysql_up{${sel}})";
      "for" = "15m";
      severity = "warning";
      summary = "The metrics exporter of a MariaDB instance does not answer.";
      description = "Prometheus has had no metrics about ${server} for 15 minutes, so the alerts about its servers and replication cannot fire. Check the pod of the Deployment ${name}-exporter in namespace ${ns}.";
    };
    MariaDBNotReady = {
      # Filling a replica again and a rolling update both make the MariaDB not
      # ready for a while.
      expr = ''max by (namespace, name) (kix_custom_resource_ready{group="k8s.mariadb.com",kind="MariaDB",namespace="${ns}",name="${name}"}) == 0'';
      "for" = "30m";
      severity = "warning";
      summary = "A MariaDB instance is not ready.";
      description = "The operator has reported ${server} as not ready for 30 minutes. While it is not ready, the operator may not apply a changed root password or renew certificates before they expire. The reason and message of the condition Ready say what is wrong: ${status}. The reason ArchiveBinlogsError means that binary logs are no longer uploaded, so a restore cannot replay the latest writes.";
    };
    MariaDBConnectionsHigh = {
      expr = "max by (namespace, job, instance) (mysql_global_status_threads_connected{${sel}} / mysql_global_variables_max_connections{${sel}}) > 0.8";
      "for" = "15m";
      severity = "warning";
      summary = "A MariaDB server is close to its connection limit.";
      description = "Server {{ $labels.instance }} of ${server} uses {{ $value | humanizePercentage }} of max_connections, and new connections fail when none is left. Look for clients that do not close connections, or raise settings.max_connections.";
    };
  }
  // lib.optionalAttrs replicated {
    MariaDBServerDown = {
      expr = "max by (namespace, job, instance) (mysql_up{${sel}}) == 0";
      "for" = "15m";
      severity = "warning";
      summary = "One MariaDB server does not answer.";
      description = "Server {{ $labels.instance }} of ${server} has not answered for 15 minutes, so fewer servers can take over from the primary. Check the pod and its log.";
    };
    MariaDBNoWritablePrimary = {
      expr = "max by (namespace, job) (mysql_global_variables_read_only{${sel}} == bool 0) == 0";
      "for" = "5m";
      severity = "critical";
      summary = "A MariaDB instance has no server that accepts writes.";
      description = "Every server of ${server} that answers has been read-only for 5 minutes, so writes fail. The operator makes the primary writable after a restart or a failover. Check that the mariadb-operator pods run, then ${status}.";
    };
    MariaDBReplicationBroken = {
      # A stopped replica has no lag, and the exporter then leaves its series
      # out. This rule therefore reads the two threads.
      expr = "${replica "slave_io_running"} * ${replica "slave_sql_running"} == 0";
      "for" = "10m";
      severity = "warning";
      summary = "A MariaDB replica has stopped replicating.";
      description = "Replica {{ $labels.instance }} of ${server} has not followed the primary for 10 minutes, so it cannot take over. ${
        if s3Bucket != null && config.replication.recoverReplicas then
          "The operator fills it again from a new backup when it cannot continue. "
        else
          ""
      }Check ${status} and the pod's log.";
    };
    MariaDBReplicationLagHigh = {
      expr = "${replica "seconds_behind_master"} > ${toString (kix.durations.toSeconds lag)}";
      "for" = "15m";
      severity = "warning";
      summary = "A MariaDB replica is far behind the primary.";
      description = "Replica {{ $labels.instance }} of ${server} is {{ $value | humanizeDuration }} behind the primary, over metrics.maxReplicationLag (${lag}). The operator does not promote a replica that is behind by more than replication.maxLag (${config.replication.maxLag}). Check its disk and CPU, and look for large transactions.";
    };
    MariaDBSemiSyncOff = {
      # The primary turns this off when no replica confirms in time, and on
      # again when one has caught up.
      expr = "max by (namespace, job) (mysql_global_status_rpl_semi_sync_master_status{${sel}}) == 0";
      "for" = "10m";
      severity = "warning";
      summary = "A MariaDB primary commits without a replica's confirmation.";
      description = "For 10 minutes, no replica of ${server} has confirmed the primary's transactions in time. If the primary is lost now, its latest transactions are lost with it. Check the replicas with ${status}.";
    };
  }
  // lib.optionalAttrs (s3Bucket != null) {
    MariaDBBackupMissing = {
      expr = "time() - max by (namespace) (kube_job_status_completion_time{${jobs}}) > ${toString (kix.durations.toSeconds backupAge)}";
      "for" = "15m";
      severity = "warning";
      summary = "A MariaDB instance has no recent backup.";
      description = "The last completed backup of ${server} is {{ $value | humanizeDuration }} old, over ${backupAge} (metrics.maxBackupAge). Check ${backupStatus} and the Jobs it names.";
    };
    MariaDBBackupNeverCompleted = {
      expr = "group by (namespace) (mysql_up{${sel}}) unless on (namespace) group by (namespace) (kube_job_status_completion_time{${jobs}})";
      "for" = "6h";
      severity = "warning";
      summary = "A MariaDB instance has no completed backup.";
      description = "Kubernetes has recorded no completed backup Job of ${server} for 6 hours. The first backup starts right after the first deploy. Check ${backupStatus}. This alert also fires when kube-state-metrics is not scraped.";
    };
  }
  // lib.optionalAttrs archiving {
    MariaDBBackupBehindPrimaryChange = {
      # Find when a server that is not the primary now last took writes, and
      # compare it with the start of the last completed backup. The window ends
      # where MariaDBBackupMissing takes over.
      expr = "max by (namespace, job) ((max_over_time(timestamp(${writable})[${backupAge}:1m]) unless on (namespace, job, instance) (${writable})) and on (namespace, job) (${writable})) > on (namespace) group_left () max by (namespace) (kube_job_status_start_time{${jobs}} and on (namespace, job_name) kube_job_status_completion_time{${jobs}})";
      "for" = "10m";
      severity = "warning";
      summary = "A MariaDB instance needs a backup after a change of its primary.";
      description = "The primary of ${server} changed after its last completed backup started. The operator can restore writes up to that change only, although it archives the later binary logs. Take a backup now: kubectl patch physicalbackup ${physicalBackup} -n ${ns} --type merge -p '{\"spec\":{\"schedule\":{\"onDemand\":\"<new value>\"}}}'. The alert ends when that backup has completed.";
    };
    MariaDBArchiveIncomplete = {
      # A server that is filled again starts to number its binary logs from 1.
      # When it is the primary, the operator takes a log for archived when the
      # bucket has one of the same server and number.
      expr = "max by (namespace, job, instance) (${logNumber}) < max by (namespace, job, instance) (max_over_time((${logNumber})[14d:10m]))";
      "for" = "10m";
      severity = "warning";
      summary = "The binary logs of a MariaDB instance are not archived.";
      description = "Server {{ $labels.instance }}, the primary of ${server}, was filled again and now writes binary log number {{ $value }}. The bucket already has logs with these numbers from before, and the operator does not upload the new ones, although it reports success. A restore cannot replay these writes. To repair it, see \"A server was filled again\" in the header of the package mariadb-cluster.";
    };
  };
} args
