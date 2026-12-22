# PrometheusRule alerts for the psmdb-cluster package. The series come from
# the exporter, one scrape per member, so `instance` is the member's address.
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
          message = "backup.schedule \"${config.backup.schedule}\" does not show how often backups run, so MongoDBBackupMissing has no threshold.";
          fix = "Set metrics.maxBackupAge to twice the longest gap between two runs plus the time a backup takes, such as \"15d\" for a weekly schedule.";
        };
  firstBackupWindow =
    if kix.durations.toSeconds backupAge < kix.durations.toSeconds "24h" then backupAge else "24h";
  doneTs = "max by (namespace, job) (mongodb_pbm_backup_last_transition_ts{${sel},status=\"done\"})";
  configuredAgo = "max by (namespace, job) (mongodb_pbm_cluster_backup_configured{${sel}} offset ${firstBackupWindow})";
  backups = "kubectl get psmdb-backup -n ${ns}";
in
kix.alerts {
  alerts = {
    MongoDBDown = {
      expr = "max by (namespace, job) (mongodb_up{${sel}}) == 0";
      "for" = "5m";
      severity = "critical";
      summary = "No member of a MongoDB replica set answers.";
      description = "No member of ${replicaSet} has answered the metrics exporter for 5 minutes, so clients cannot connect. Check ${status} and the logs of the pods ${name}-rs0-0 and up.";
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
      description = "The members of ${replicaSet} that answer have had no primary for 5 minutes, so every write fails. A primary needs a majority of the members. Check ${status} and the logs of the pods that are not ready.";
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
        expr = "${configuredAgo} == 1 unless on (namespace, job) ${doneTs}";
        "for" = "15m";
        severity = "warning";
        summary = "A MongoDB replica set has never completed a backup.";
        description = "Backups of ${replicaSet} have been configured for ${firstBackupWindow}, and none has completed. Check ${backups} and the log of the backup-agent containers.";
      };
      MongoDBBackupFailed = {
        expr = "max by (namespace, job, type) (mongodb_pbm_cluster_backup_failures_since_last_success{${sel}}) > 0";
        "for" = "5m";
        severity = "warning";
        summary = "The latest backup of a MongoDB replica set failed.";
        description = "Backups of ${replicaSet} have failed since the last one that completed. Failed {{ $labels.type }} backups: {{ $value }}. The alert clears when a backup completes. ${backups} shows the error.";
      };
    }
    // lib.optionalAttrs config.backup.pointInTimeRecovery {
      MongoDBOplogUploadStalled = {
        expr = "time() - max by (namespace, job) (mongodb_pbm_cluster_pitr_recovery_point_ts{${sel}}) > 3600";
        "for" = "15m";
        severity = "warning";
        summary = "Point-in-time recovery of a MongoDB replica set is falling behind.";
        description = "The newest oplog uploaded for ${replicaSet} is {{ $value | humanizeDuration }} old. A restore cannot reach any later moment. Uploads run every ten minutes and pause during a logical backup. Check the log of the backup-agent containers.";
      };
    }
  );
} args
