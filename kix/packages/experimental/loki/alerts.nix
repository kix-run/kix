# The loki package's alert rules, through kix.monitor. They read the
# merged settings and the options, so the function names every argument
# kix.monitor reads. default.nix lists the rules in its header.
{
  kix,
  name,
  renderConfig,
}:
{
  self,
  config,
  scope,
  lib,
  prometheus ? null,
  s3Bucket ? null,
  alertmanager ? null,
  prometheusServer ? null,
  ...
}@args:
let
  sel = ''namespace="${scope.namespaceName}",service="${self.service.out.name}"'';
  by = "by (namespace, service)";
  instance = "Loki ${scope.namespaceName}/${name}";
  rendered = renderConfig {
    inherit
      config
      s3Bucket
      alertmanager
      prometheusServer
      ;
    inherit (self) headlessService;
  };
  onBucket = rendered.bucket != null;
  inherit (rendered) replicas;
  # With several replicas a pod's own failure is the alert's subject, so
  # the rules about one pod keep its `pod` label.
  perPod = if replicas > 1 then "by (namespace, service, pod)" else by;
  thePod = if replicas > 1 then "pod {{ $labels.pod }} of ${instance}" else instance;
  ThePod = if replicas > 1 then "Pod {{ $labels.pod }} of ${instance}" else instance;
  volumeOf = if replicas > 1 then "The volume of ${thePod}" else "${instance}'s volume";
  merged = rendered.merged;
  store = if onBucket then "its bucket" else "its volume";

  # The alerts read these settings keys, so a value of the wrong type
  # fails here with the key's name rather than in a PromQL string.
  setting =
    path: default: check: expected:
    let
      v = lib.attrByPath path default merged;
    in
    if check v then
      v
    else
      scope.fail {
        option = "settings.${lib.concatStringsSep "." path}";
        message = "settings.${lib.concatStringsSep "." path} must be ${expected} (it is ${builtins.toJSON v}).";
      };
  isRatio = v: (builtins.isInt v || builtins.isFloat v) && v >= 0 && v <= 1;
  walEnabled = setting [ "ingester" "wal" "enabled" ] true builtins.isBool "true or false";
  # Loki's default. At this share of the volume the ingester refuses
  # every push; 0 turns the refusal off.
  fullAt = setting [ "ingester" "wal" "disk_full_threshold" ] 0.9 isRatio "a number from 0 to 1";
  nearlyFullAt = fullAt - 0.1;
  retentionEnabled = setting [
    "compactor"
    "retention_enabled"
  ] false builtins.isBool "true or false";

  percent = x: "${toString (builtins.floor (x * 100 + 0.5))}%";
  # With a bucket the volume holds no flushed chunks, so retention
  # frees little of it.
  diskAdvice =
    if onBucket then
      "Expand the PersistentVolumeClaim and check whether chunk flushes to the bucket are failing (LokiChunkFlushFailing). With S3 storage, the volume holds only the write-ahead log and working index files, so shortening retention frees little space."
    else
      "Shorten retention.period or retention.streams, or expand the PersistentVolumeClaim.";
  memoryLimit = config.resources.limits.memory or null;
  memoryBytes = if memoryLimit == null then null else kix.parseQuantity "memory" memoryLimit;
  # Go durations in whole hours, minutes, and seconds, such as "10m"
  # or "1h30m", which is how Loki's settings write intervals.
  intervalSeconds =
    path: default:
    kix.durations.toSeconds (
      setting path default (
        v: builtins.isString v && builtins.match "([0-9]+[hms])+" v != null
      ) "a duration in hours, minutes, and seconds, such as \"10m\" or \"1h30m\""
    );
  compactionInterval = intervalSeconds [ "compactor" "compaction_interval" ] "10m";
  # Loki's default of 0 applies retention on every compaction run.
  retentionInterval =
    let
      r = intervalSeconds [ "compactor" "apply_retention_interval" ] "0s";
    in
    if r > 0 then r else compactionInterval;
  # One missed run does not fire; the hour covers a slow run.
  staleAfter =
    interval:
    if config.metrics.maxCompactionAge != null then
      config.metrics.maxCompactionAge
    else
      kix.durations.fromSeconds (lib.max (3 * 3600) (2 * interval + 3600));
  compactionAge = staleAfter compactionInterval;
  retentionAge = staleAfter retentionInterval;

  # Loki creates a status="success" series at its first success, so
  # the alert compares the success counter with a target that was
  # scraped `age` ago and is up now.
  noSuccessFor =
    counter: age:
    "(max ${by} (up{${sel}} offset ${age}) and on (namespace, service) max ${by} (up{${sel}} == 1)) unless on (namespace, service) (sum ${by} (increase(${counter}{${sel},status=\"success\"}[${age}])) > 0)";

  requests =
    filter:
    "sum by (namespace, service, route) (rate(loki_request_duration_seconds_count{${sel}${filter}}[5m]))";
  failed = requests '',status_code=~"5.."'';
  total = requests "";

  # The ruler's own failures, with `rules` set. Loki labels the ruler's
  # metrics with the tenant: `user` on the rule and notifier metrics,
  # `tenant` on the remote-write ones.
  rulesOn = config.rules != { };
  sendsAlerts = rulesOn && merged ? ruler.alertmanager_url;
  writesRemote = rulesOn && (merged.ruler.remote_write.enabled or false) == true;
in
kix.monitor {
  service = "service";
  port = "http";
  alerts = {
    # With several pods a write needs two live ingesters, so one pod down
    # is a warning (LokiPodDown) and two are an outage.
    LokiDown =
      if replicas > 1 then
        {
          expr = "sum ${by} (up{${sel}}) < 2 or absent(up{${sel}})";
          "for" = "10m";
          severity = "critical";
          summary = "Loki is down.";
          description = "Prometheus has scraped fewer than two running pods of ${instance} for 10 minutes. A write needs two live ingesters, so Loki refuses every push, and senders hold or drop the logs. Check statefulset/${name} and its pods' events.";
        }
      else
        {
          expr = "sum ${by} (up{${sel}}) == 0 or absent(up{${sel}})";
          "for" = "10m";
          severity = "critical";
          summary = "Loki is down.";
          description = "Prometheus has scraped no running ${instance} for 10 minutes, so it accepts no logs and answers no queries. Check statefulset/${name} and its pod's events.";
        };
  }
  // lib.optionalAttrs (replicas > 1) {
    LokiPodDown = {
      expr = "max ${perPod} (up{${sel}}) == 0";
      "for" = "10m";
      severity = "warning";
      summary = "A Loki pod is down.";
      description = "Prometheus has found ${thePod} down for 10 minutes. The other pods take writes and answer queries, but one more pod down refuses every push. Check the pod's events and log.";
    };
  }
  // {
    LokiCompactionStale = {
      expr = noSuccessFor "loki_boltdb_shipper_compact_tables_operation_total" compactionAge;
      "for" = "15m";
      severity = "warning";
      summary = "Loki has not compacted its index recently.";
      description = "${instance} has completed no index compaction in ${compactionAge}. Queries slow down as index files accumulate. Check its log for \"failed to run compaction\".";
    };
    LokiChunkFlushFailing = {
      expr = "sum ${by} (increase(loki_ingester_chunks_flush_failures_total{${sel}}[10m])) > 0";
      "for" = "15m";
      severity = "warning";
      summary = "Loki fails to flush chunks to storage.";
      description = "${instance} has failed to write chunks to ${store} for 15 minutes. Unflushed chunks stay in memory and in the write-ahead log, so memory use grows. Check its log for \"failed to flush\" and ${
        if onBucket then
          "verify that the S3 endpoint is reachable and the bucket credentials have write access"
        else
          "the volume's free space"
      }.";
    };
    LokiWALCheckpointFailing = {
      expr = "sum ${by} (increase(loki_ingester_checkpoint_creations_failed_total{${sel}}[15m])) > 0";
      "for" = "15m";
      severity = "warning";
      summary = "Loki fails to checkpoint its write-ahead log.";
      description = "${instance} has failed to write a write-ahead log checkpoint for 15 minutes. The log grows, and the next restart replays more of it. Check the volume's free space and the pod's log.";
    };
    LokiDiscardingLogs = {
      expr = ''sum by (namespace, service, reason) (rate(loki_discarded_samples_total{${sel},reason=~"rate_limited|per_stream_rate_limit|stream_limit"}[5m])) > 0'';
      "for" = "15m";
      severity = "warning";
      summary = "Loki drops log lines at a configured limit.";
      description = "${instance} has dropped log lines for 15 minutes with reason {{ $labels.reason }}, {{ $value | humanize }} lines per second. Raise the matching limit in settings.limits_config, or reduce what the senders ship.";
    };
    LokiRequestErrors = {
      expr = "${failed} / ${total} > ${toString config.metrics.requestErrorRatio} and ${total} > ${toString config.metrics.requestErrorMinRate}";
      "for" = "15m";
      severity = "warning";
      summary = "Loki answers many requests with a server error.";
      description = "{{ $value | humanizePercentage }} of ${instance}'s requests on route {{ $labels.route }} have failed with a 5xx status for 15 minutes. Check the pod's log for the route's errors.";
    };
    # A recovered panic is a single event; the 15-minute window keeps
    # the alert active for 15 minutes after it, so `for` is omitted.
    LokiPanics = {
      expr = "sum ${by} (increase(loki_panic_total{${sel}}[15m])) > 0";
      severity = "warning";
      summary = "Loki recovered from a panic.";
      description = "${instance} panicked while serving a request in the last 15 minutes and failed that request. The pod's log holds the stack trace.";
    };
  }
  # Loki updates loki_ingester_wal_disk_usage_percent only while
  # disk_full_threshold is above 0, so both disk rules need it.
  // lib.optionalAttrs (walEnabled && fullAt > 0) {
    LokiDiskNearlyFull = {
      expr = "max ${perPod} (loki_ingester_wal_disk_usage_percent{${sel}}) > ${toString nearlyFullAt}";
      "for" = "15m";
      severity = "warning";
      summary = "Loki's volume is nearly full.";
      description = "${volumeOf} is {{ $value | humanizePercentage }} full; at ${percent fullAt} ${
        if replicas > 1 then "that pod" else "Loki"
      } refuses every push. ${diskAdvice}";
    };
    LokiIngestionRefusedDiskFull =
      if replicas > 1 then
        {
          expr = "count ${by} (loki_ingester_wal_disk_usage_percent{${sel}} >= ${toString fullAt}) >= 2";
          "for" = "5m";
          severity = "critical";
          summary = "Loki refuses all pushes because its volumes are full.";
          description = "{{ $value }} pods of ${instance} have volumes at or above settings.ingester.wal.disk_full_threshold (${percent fullAt}). A write needs two ingesters that take it, so Loki refuses every push and senders hold or drop the logs. ${diskAdvice}";
        }
      else
        {
          expr = "max ${by} (loki_ingester_wal_disk_usage_percent{${sel}}) >= ${toString fullAt}";
          "for" = "5m";
          severity = "critical";
          summary = "Loki refuses all pushes because its volume is full.";
          description = "${volumeOf} is {{ $value | humanizePercentage }} full, at or above settings.ingester.wal.disk_full_threshold (${percent fullAt}), so Loki refuses every push and senders hold or drop the logs. ${diskAdvice}";
        };
  }
  // lib.optionalAttrs (walEnabled && fullAt > 0 && replicas > 1) {
    LokiPodDiskFull = {
      expr = "max ${perPod} (loki_ingester_wal_disk_usage_percent{${sel}}) >= ${toString fullAt}";
      "for" = "5m";
      severity = "warning";
      summary = "A Loki pod refuses pushes because its volume is full.";
      description = "${volumeOf} is {{ $value | humanizePercentage }} full, at or above settings.ingester.wal.disk_full_threshold (${percent fullAt}), so that pod refuses every push. The other pods take writes while two of them can. ${diskAdvice}";
    };
  }
  # Chunks can reach the bucket while the index that finds them does
  # not; queries then miss those lines.
  // lib.optionalAttrs onBucket {
    LokiIndexUploadFailing = {
      expr = ''sum ${by} (increase(loki_tsdb_shipper_tables_upload_operation_total{${sel},status="failure"}[15m])) > 0'';
      "for" = "15m";
      severity = "warning";
      summary = "Loki fails to upload its index to the bucket.";
      description = "${instance} has failed to upload index tables to its bucket for 15 minutes. Queries can miss logs whose index tables have not been uploaded, and losing the volume claim before an upload succeeds makes those logs unrecoverable. Check its log for \"failed to upload\" and verify that the S3 endpoint is reachable and the bucket credentials have write access.";
    };
  }
  // lib.optionalAttrs retentionEnabled {
    LokiRetentionStale = {
      expr = noSuccessFor "loki_compactor_apply_retention_operation_total" retentionAge;
      "for" = "15m";
      severity = "warning";
      summary = "Loki has not applied retention recently.";
      description = "${instance} has completed no retention run in ${retentionAge}, so it deletes no expired logs and ${store} keeps growing. Check its log for \"failed to apply retention\".";
    };
  }
  // lib.optionalAttrs rulesOn {
    LokiRuleEvaluationFailing = {
      expr = "sum by (namespace, service, user, rule_group) (increase(loki_prometheus_rule_evaluation_failures_total{${sel}}[15m])) > 0";
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ruler is failing to evaluate rules.";
      description = "${instance} has failed to evaluate rules in group {{ $labels.rule_group }} for tenant {{ $labels.user }} for 15 minutes. Alerts in that group will not fire and recording rules will not write metrics. Check the Loki pod logs for evaluation errors, such as invalid LogQL queries or exceeded query limits.";
    };
  }
  # The alertmanager package's Service is found by DNS SRV record; a lookup
  # that fails leaves the ruler with no Alertmanager, and every alert is
  # dropped.
  // lib.optionalAttrs sendsAlerts {
    # With several pods each runs its own share of the rules, so a pod
    # whose ruler found no Alertmanager drops its share however many the
    # others found.
    LokiRulerNoAlertmanager = {
      expr = "${
        if replicas > 1 then
          "min by (namespace, service, pod, user)"
        else
          "max by (namespace, service, user)"
      } (loki_prometheus_notifications_alertmanagers_discovered{${sel}}) == 0";
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ruler has discovered no Alertmanager endpoints.";
      description = "${ThePod}'s ruler has discovered no Alertmanager endpoints for tenant {{ $labels.user }} for 15 minutes, so firing alerts are being dropped. Check the Loki pod logs for \"Error refreshing DNS targets\" and verify that the Alertmanager pods are Ready.";
    };
  }
  // lib.optionalAttrs writesRemote {
    LokiRulerRemoteWriteBehind = {
      expr = "max by (namespace, service, tenant, remote_name) (loki_ruler_wal_prometheus_remote_storage_highest_timestamp_in_seconds{${sel}} - ignoring (remote_name, url) group_right loki_ruler_wal_prometheus_remote_storage_queue_highest_sent_timestamp_seconds{${sel}}) > 600";
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ruler is falling behind on remote write.";
      description = "${instance}'s ruler is {{ $value | humanizeDuration }} behind on sending recorded metrics for tenant {{ $labels.tenant }} to {{ $labels.remote_name }}, leaving gaps in dashboards and alerts that query those series. Check the Loki pod logs for \"Failed to send batch\" and verify that the remote-write endpoint is reachable.";
    };
  }
  # Each pod reports the ingesters it sees in its ring. A pod that is
  # missing, or one cut off from the others after a network split, leaves
  # fewer than `replicas`. With two of three, writes go on. With one, every
  # push is refused (LokiRequestErrors).
  // lib.optionalAttrs (replicas > 1) {
    LokiRingMembersMissing = {
      expr = ''min ${perPod} (loki_ring_members{${sel},name="ingester",state="ACTIVE"}) < ${toString replicas}'';
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ring has fewer members than it has replicas.";
      description = "For 15 minutes pod {{ $labels.pod }} of ${instance} has seen {{ $value }} active ingesters in its ring, of ${toString replicas}. A write needs two of the three ingesters that hold its stream, so one more lost pod refuses pushes. Check that every pod of statefulset/${name} runs, and read the pods' logs for memberlist errors.";
    };
  }
  // lib.optionalAttrs (memoryBytes != null && memoryBytes > 0) {
    LokiMemoryNearLimit = {
      expr = "max ${perPod} (process_resident_memory_bytes{${sel}}) / ${toString memoryBytes} > 0.9";
      "for" = "15m";
      severity = "warning";
      summary = "Loki is near its memory limit.";
      description = "${ThePod} uses {{ $value | humanizePercentage }} of its ${toString memoryLimit} memory limit. Unflushed chunks are held in memory; an OOM kill replays the write-ahead log on restart. Raise resources.limits.memory.";
    };
  };
} args
