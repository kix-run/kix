# PrometheusRule alerts for the percona-mongodb-cluster package. The series come
# from the exporter, one scrape per member, so `instance` is the member's
# address.
{
  config,
  scope,
  lib,
  kix,
  prometheus ? null,
  ...
}@args:
let
  name = scope.instanceName;
  ns = scope.namespaceName;
  sel = ''namespace="${ns}",job="${name}-exporter"'';
  replicaSet = "MongoDB replica set ${ns}/${name}";
  status = "kubectl get psmdb ${name} -n ${ns}";
  lag = config.metrics.maxReplicationLag;
  backupAge =
    if config.metrics.maxBackupAge != null then
      config.metrics.maxBackupAge
    else
      let
        derived = kix.schedules.staleAfter config.backup.schedule;
      in
      if derived != null then
        derived
      else
        scope.fail {
          option = "metrics.maxBackupAge";
          message = "Kix cannot work out from backup.schedule \"${config.backup.schedule}\" how often backups run, so the alert MongoDBBackupMissing has no threshold.";
          fix = "Set metrics.maxBackupAge to twice the longest gap between two runs plus the time a backup takes, such as \"63d\" for a monthly schedule.";
        };
  # How long backups may be configured before the alert asks for a completed
  # one. The rule looks this far back, so the window must fit inside the 7
  # days that the prometheus package keeps by default.
  firstBackupWindow =
    if kix.durations.toSeconds backupAge > kix.durations.toSeconds "6d" then "6d" else backupAge;
  # With a weekly or rarer schedule, or one whose period Kix cannot read, the
  # alert can fire before the first backup is due.
  firstBackupMayBeLater =
    let
      period = kix.schedules.period config.backup.schedule;
    in
    period == null || period > kix.durations.toSeconds firstBackupWindow;
  doneTs = "max by (namespace, job) (mongodb_pbm_backup_last_transition_ts{${sel},status=\"done\"})";
  configured =
    offset: "max by (namespace, job) (mongodb_pbm_cluster_backup_configured{${sel}}${offset}) == 1";
  recoveryPointTs = "max by (namespace, job) (mongodb_pbm_cluster_pitr_recovery_point_ts{${sel}})";
  backups = "kubectl get psmdb-backup -n ${ns}";
in
kix.alerts {
  alerts = {
    MongoDBDown = {
      expr = "max by (namespace, job) (mongodb_up{${sel}}) == 0";
      "for" = "5m";
      severity = "critical";
      summary = "No member of a MongoDB replica set answers.";
      description = "No member of ${replicaSet} has answered the metrics exporter for 5 minutes, so clients probably cannot connect either. Check ${status} and the logs of the pods ${name}-rs0-0 and up.";
    };
    MongoDBExporterDown = {
      expr = "absent(mongodb_up{${sel}})";
      "for" = "15m";
      severity = "warning";
      summary = "The metrics exporter of a MongoDB replica set does not answer.";
      description = "Prometheus has had no metrics about ${replicaSet} for 15 minutes, so no other alert about it can fire. Check the pods of the Deployment ${name}-exporter in namespace ${ns}.";
    };
    MongoDBNoPrimary = {
      expr = "max by (namespace, job) (mongodb_rs_myState{${sel}} == bool 1) == 0";
      "for" = "5m";
      severity = "critical";
      summary = "A MongoDB replica set has no primary.";
      description = "No member of ${replicaSet} that answers the metrics exporter has been the primary for 5 minutes, so writes probably fail. A primary needs a majority of the members. Check ${status} and the logs of the pods that are not ready.";
    };
    MongoDBConnectionsHigh = {
      expr = "max by (namespace, job, instance) (mongodb_ss_connections{${sel},conn_type=\"current\"} / ignoring (conn_type) (mongodb_ss_connections{${sel},conn_type=\"current\"} + ignoring (conn_type) mongodb_ss_connections{${sel},conn_type=\"available\"})) > 0.8";
      "for" = "15m";
      severity = "warning";
      summary = "A MongoDB member is close to its connection limit.";
      description = "Member {{ $labels.instance }} of ${replicaSet} uses {{ $value | humanizePercentage }} of its connections, and new connections fail when none is left. Look for clients that open a connection pool for each request.";
    };
  }
  // lib.optionalAttrs (config.replicas > 1) {
    MongoDBMemberDown = {
      expr = "max by (namespace, job, instance) (mongodb_up{${sel}}) == 0";
      "for" = "15m";
      severity = "warning";
      summary = "A member of a MongoDB replica set does not answer.";
      description = "Member {{ $labels.instance }} of ${replicaSet} has not answered for 15 minutes. Without a majority of its ${toString config.replicas} members the replica set stops accepting writes. Check the member's pod and its log.";
    };
    MongoDBReplicationLagHigh = {
      expr = "(scalar(max(mongodb_rs_members_optimeDate{${sel},member_state=\"PRIMARY\"})) - max by (namespace, job, member_idx) (mongodb_rs_members_optimeDate{${sel},member_state=\"SECONDARY\"})) / 1000 > ${toString (kix.durations.toSeconds lag)}";
      "for" = "15m";
      severity = "warning";
      summary = "A MongoDB secondary is far behind the primary.";
      description = "Secondary {{ $labels.member_idx }} of ${replicaSet} is {{ $value | humanizeDuration }} behind the primary, over metrics.maxReplicationLag (${lag}). Check the member's disk and CPU, and the network to the primary.";
    };
  }
  // lib.optionalAttrs (config.backup != null) (
    {
      MongoDBBackupMissing = {
        expr = "time() - ${doneTs} > ${toString (kix.durations.toSeconds backupAge)}";
        "for" = "5m";
        severity = "warning";
        summary = "A MongoDB replica set has no recent backup.";
        description = "The last completed backup of ${replicaSet} is {{ $value | humanizeDuration }} old, over ${backupAge} (metrics.maxBackupAge). Check ${backups} and the log of the backup-agent containers.";
      };
      MongoDBBackupNeverCompleted = {
        # Without the second condition, an exporter that stops answering would
        # look like a replica set without backups.
        expr = "${configured " offset ${firstBackupWindow}"} and on (namespace, job) ${configured ""} unless on (namespace, job) ${doneTs}";
        "for" = "15m";
        severity = "warning";
        summary = "A MongoDB replica set has no completed backup.";
        description = "Backups of ${replicaSet} have been configured for at least ${firstBackupWindow}, and no completed backup is recorded. ${lib.optionalString firstBackupMayBeLater "With this schedule, the first backup may not be due yet. "}Check ${backups} and the log of the backup-agent containers.";
      };
      MongoDBBackupFailed = {
        expr = "max by (namespace, job, type) (mongodb_pbm_cluster_backup_failures_since_last_success{${sel}}) > 0";
        "for" = "5m";
        severity = "warning";
        summary = "Backups of a MongoDB replica set fail.";
        description = "{{ $value }} {{ $labels.type }} backups of ${replicaSet} have failed since the last {{ $labels.type }} backup that completed. The alert clears when a {{ $labels.type }} backup completes. For the error, run ${backups} -o yaml and read status.error.";
      };
    }
    // lib.optionalAttrs config.backup.pointInTimeRecovery {
      MongoDBOplogUploadStalled = {
        # The second half covers a replica set that has a backup and has never
        # uploaded any oplog.
        expr = "time() - ${recoveryPointTs} > 3600 or (time() - min by (namespace, job) (mongodb_pbm_backup_last_transition_ts{${sel},status=\"done\"}) > 3600 unless on (namespace, job) ${recoveryPointTs})";
        "for" = "15m";
        severity = "warning";
        summary = "Point-in-time recovery of a MongoDB replica set is falling behind.";
        description = "${replicaSet} has uploaded no oplog for {{ $value | humanizeDuration }}. For that time, a restore can only return to a completed backup, not to a moment you choose. Uploads run every ten minutes and pause during a logical backup. After a restore they start again with the next completed backup. Check the log of the backup-agent containers.";
      };
    }
  );
} args
