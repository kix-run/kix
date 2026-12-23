# Alerts of ceph-cluster, from the metrics of the Ceph manager's prometheus
# module.
{
  clusterName,
  ns,
  # Return how many disks `config` gives to Ceph.
  diskCount,
}:

# DI passes a build function only the arguments its formals name, so this
# one names those kix.alerts reads.
{
  config,
  scope,
  lib,
  kix,
  prometheus ? null,
  ...
}@args:

let
  sel = ''namespace="${ns}",job="${ns}/${clusterName}-mgr"'';
  cluster = "Ceph cluster ${ns}/${clusterName}";
  # A health check by its code. The series is 0 after the check clears.
  check = code: "max by (namespace, name) (ceph_health_detail{${sel},name=\"${code}\"}) == 1";
  health = "Run `ceph health detail` in the Rook operator's pod, or read `kubectl get cephcluster ${clusterName} -n ${ns} -o yaml`";
  monitors = config.monitors.count;
  majority = monitors / 2 + 1;
  disks = diskCount config;
in
kix.alerts {
  name = clusterName;
  alerts = {
    CephMetricsMissing = {
      expr = "absent(ceph_health_status{${sel}})";
      "for" = "15m";
      severity = "critical";
      summary = "A Ceph cluster reports no metrics.";
      description = "The active manager of ${cluster} has reported no metrics for 15 minutes, so no other Ceph alert can fire. Volumes cannot be created or resized without a manager. Check the pods with the label app=rook-ceph-mgr in ${ns}.";
    };
    CephHealthError = {
      expr = "max by (namespace) (ceph_health_status{${sel}}) == 2";
      "for" = "5m";
      severity = "critical";
      summary = "A Ceph cluster reports HEALTH_ERR.";
      description = "${cluster} has reported HEALTH_ERR for 5 minutes. Data can be unavailable or at risk. ${health}.";
    };
    CephHealthWarning = {
      expr = "max by (namespace) (ceph_health_status{${sel}}) == 1";
      "for" = "30m";
      severity = "warning";
      summary = "A Ceph cluster reports HEALTH_WARN.";
      description = "${cluster} has reported HEALTH_WARN for 30 minutes. ${health}.";
    };
    CephDataUnavailable = {
      expr = check "PG_AVAILABILITY";
      "for" = "5m";
      severity = "critical";
      summary = "Some data in a Ceph cluster cannot be read or written.";
      description = "Placement groups of ${cluster} have been inactive for 5 minutes, so reads and writes to their data wait. This happens when the OSDs that hold the copies are down. Check the pods with the label app=rook-ceph-osd in ${ns}.";
    };
    CephDataDegraded = {
      expr = check "PG_DEGRADED";
      "for" = "1h";
      severity = "warning";
      summary = "Some data in a Ceph cluster has too few copies.";
      description = "Data in ${cluster} has had fewer copies than its pool asks for during the last hour, so losing another disk can lose data. Check for OSDs that are down, and that enough nodes or zones have free space for the missing copies.";
    };
    CephOsdFull = {
      expr = check "OSD_FULL";
      "for" = "1m";
      severity = "critical";
      summary = "A full disk blocks writes to a Ceph cluster.";
      description = "An OSD of ${cluster} is full, and Ceph refuses writes to the pools on it. Add disks to `storage`, or delete data that is no longer needed.";
    };
    CephOsdNearFull = {
      expr = check "OSD_NEARFULL";
      "for" = "15m";
      severity = "warning";
      summary = "A disk of a Ceph cluster is nearly full.";
      description = "An OSD of ${cluster} is over 85% full. At 95% Ceph refuses writes. Add disks to `storage`, or delete data that is no longer needed.";
    };
    CephOsdDown = {
      expr = "max by (namespace, ceph_daemon) (ceph_osd_up{${sel}}) == 0";
      "for" = "15m";
      severity = "warning";
      summary = "A Ceph storage daemon is down.";
      description = "{{ $labels.ceph_daemon }} of ${cluster} has been down for 15 minutes. Check its pod in ${ns}, its node, and its disk.";
    };
    # Rook skips a disk that it cannot use and still reports the cluster as
    # Ready. The second operand counts 0 when Ceph has no OSD at all.
    CephOsdMissing = {
      expr = "(count by (namespace) (ceph_osd_up{${sel}}) or max by (namespace) (ceph_health_status{${sel}}) * 0) < ${toString disks}";
      "for" = "30m";
      severity = "warning";
      summary = "Ceph does not use every disk it was given.";
      description = "${cluster} has {{ $value }} OSDs, but `storage` lists ${toString disks} disks. Rook skips a disk that is missing or holds a file system or a partition table. The logs of the Jobs with the label app=rook-ceph-osd-prepare in ${ns} name the skipped disk and the reason. After you clear the disk, restart the Rook operator.";
    };
    # Rook keeps an OSD whose disk left `storage`, and does not update it with
    # the others when its node left too (pkg/operator/ceph/cluster/osd/update.go
    # upstream).
    CephOsdNotInStorage = {
      expr = "count by (namespace) (ceph_osd_up{${sel}}) > ${toString disks}";
      "for" = "30m";
      severity = "warning";
      summary = "Ceph still has a disk that was removed from `storage`.";
      description = "${cluster} has {{ $value }} OSDs, but `storage` lists ${toString disks} disks. An OSD stays in Ceph until someone purges it, and an upgrade can leave it on the old version. Compare `ceph osd tree` in the Rook operator's pod with `storage`. Add the disk to `storage` again, or finish its removal as the section \"Remove one disk\" of the Kix guide \"Run Ceph storage with Rook\" describes.";
    };
    CephSlowOperations = {
      expr = check "SLOW_OPS";
      "for" = "15m";
      severity = "warning";
      summary = "Requests to a Ceph cluster are slow.";
      description = "Requests to ${cluster} have waited more than 30 seconds during the last 15 minutes. Look for a failing or overloaded disk and for network problems between the nodes. ${health}.";
    };
    CephDaemonCrashed = {
      expr = check "RECENT_CRASH";
      "for" = "1m";
      severity = "warning";
      summary = "A Ceph daemon crashed.";
      description = "A daemon of ${cluster} crashed in the last two weeks. Read the report with `ceph crash ls` and `ceph crash info <id>` in the Rook operator's pod. `ceph crash archive-all` clears this alert.";
    };
  }
  // lib.optionalAttrs (monitors > 1) {
    CephMonitorQuorumAtRisk = {
      expr = "sum by (namespace) (ceph_mon_quorum_status{${sel}}) <= ${toString majority} and sum by (namespace) (ceph_mon_quorum_status{${sel}}) < ${toString monitors}";
      "for" = "15m";
      severity = "critical";
      summary = "A Ceph cluster is one monitor away from stopping.";
      description = "{{ $value }} of the ${toString monitors} monitors of ${cluster} are in quorum, and ${toString majority} are needed. If one more fails, all storage of the cluster stops. Check the pods with the label app=rook-ceph-mon in ${ns}.";
    };
  };
} args
