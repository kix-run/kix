# The alerts that the loki and loki-microservices packages share, and what
# both derive from an instance's merged settings and options.
# ../loki/default.nix holds the documentation.
{ lib, kix }:
{
  scope,
  config,
  # The instance's config.yaml, after `settings` is merged.
  merged,
  onBucket,
  # The PromQL matchers of every Loki pod, and a function from a component,
  # such as "ingester", to the matchers of its pods.
  sel,
  selOf,
  # The labels that name the instance, one component of it, and one pod.
  instanceLabels,
  componentLabels,
  podLabels,
  # What the texts call the instance and one pod, and a function from a
  # component to what they call it.
  instance,
  thePod,
  the,
  # The number of ingesters, and how many of the ingesters that hold a stream
  # must take a push.
  ingesters,
  quorum,
}:
let
  byInstance = "by (${instanceLabels})";
  byComponent = "by (${componentLabels})";
  byPod = "by (${podLabels})";
  store = if onBucket then "the bucket" else "the volume";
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
  # Loki's default. At this share of the volume the ingester refuses
  # every push; 0 turns the refusal off.
  fullAt = setting [ "ingester" "wal" "disk_full_threshold" ] 0.9 isRatio "a number from 0 to 1";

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

  rulesOn = config.rules != { };
  walEnabled = setting [ "ingester" "wal" "enabled" ] true builtins.isBool "true or false";
  # Loki updates loki_ingester_wal_disk_usage_percent only while
  # disk_full_threshold is above 0, so every disk rule needs it.
  watchesDisk = walEnabled && fullAt > 0;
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

  compactionAge = staleAfter compactionInterval;
  retentionAge = staleAfter retentionInterval;

  # Return an expression that holds while `counter` has counted no success
  # for `age` on a compactor that was scraped `age` ago and is up now. Loki
  # creates a status="success" series at its first success.
  noSuccessFor =
    counter: age:
    let
      compactor = selOf "compactor";
      on = "on (${instanceLabels})";
    in
    "(max ${byInstance} (up{${compactor}} offset ${age}) and ${on} max ${byInstance} (up{${compactor}} == 1)) unless ${on} (sum ${byInstance} (increase(${counter}{${compactor},status=\"success\"}[${age}])) > 0)";

  # Loki keeps a chunk whose flush failed in memory and in the write-ahead
  # log, and tries again until the store takes it, so a short outage of the
  # store loses nothing. A failure stays in the window for 15 minutes, so a
  # single outage fires an alert only when it lasts longer than the alert's
  # `for` less 15 minutes.
  flushes = counter: "sum ${byPod} (increase(${counter}{${selOf "ingester"}}[15m]))";
  failedFlushes = flushes "loki_ingester_chunks_flush_failures_total";

  requests =
    filter:
    "sum by (${componentLabels}, route) (rate(loki_request_duration_seconds_count{${sel}${filter}}[5m]))";
  failedRequests = requests '',status_code=~"5.."'';
  allRequests = requests "";

  checkStore =
    if onBucket then
      "verify that the S3 endpoint is reachable and the bucket credentials have write access"
    else
      "the volume's free space";
in
{
  inherit
    fullAt
    watchesDisk
    percent
    diskAdvice
    rulesOn
    ;
  sendsAlerts = rulesOn && merged ? ruler.alertmanager_url;

  alerts = {
    LokiCompactionStale = {
      expr = noSuccessFor "loki_boltdb_shipper_compact_tables_operation_total" compactionAge;
      "for" = "15m";
      severity = "warning";
      summary = "Loki has not compacted its index recently.";
      description = "No index compaction has completed on ${the "compactor"} in ${compactionAge}. Queries slow down as index files accumulate. Check its log for \"failed to run compaction\".";
    };
    LokiChunkFlushFailing = {
      expr = "${failedFlushes} / ${flushes "loki_ingester_chunks_flush_requests_total"} > 0.5";
      "for" = "30m";
      severity = "warning";
      summary = "Loki fails to flush chunks to storage.";
      description = "For 30 minutes more than half of the chunk writes to ${store} have failed on ${thePod}, {{ $value | humanizePercentage }} now. Loki tries them again. Until they succeed the chunks stay in memory and in the write-ahead log, so memory use grows. Check the pod's log for \"failed to flush\" and ${checkStore}.";
    };
    # Loki waits at most a minute between tries, and a try ends after
    # `ingester.flush_op_timeout` (10 minutes by default), so a chunk that the
    # store always refuses fails in every window, among many that succeed.
    LokiChunkFlushStuck = {
      expr = "${failedFlushes} > 0";
      "for" = "2h";
      severity = "warning";
      summary = "Loki keeps failing to flush some chunks.";
      description = "Chunk writes to ${store} have kept failing for 2 hours on ${thePod}, {{ $value | printf \"%.0f\" }} in the last 15 minutes. Either ${store} refuses the same chunk every time, or it fails often. A refused chunk exists only in memory and in the write-ahead log. Compare the labels in the \"failed to flush\" lines of the pod's log: the same stream again and again means a refused chunk, and the line gives the reason.";
    };
    LokiWALCheckpointFailing = {
      expr = "sum ${byInstance} (increase(loki_ingester_checkpoint_creations_failed_total{${sel}}[15m])) > 0";
      "for" = "15m";
      severity = "warning";
      summary = "Loki fails to checkpoint its write-ahead log.";
      description = "Write-ahead log checkpoints have failed on ${the "ingester"} for 15 minutes. The log grows, and the next restart replays more of it. Check the volume's free space and the pods' logs.";
    };
    LokiDiscardingLogs = {
      expr = ''sum by (${instanceLabels}, reason) (rate(loki_discarded_samples_total{${sel},reason=~"rate_limited|per_stream_rate_limit|stream_limit"}[5m])) > 0'';
      "for" = "15m";
      severity = "warning";
      summary = "Loki drops log lines at a configured limit.";
      description = "${instance} has dropped log lines for 15 minutes with reason {{ $labels.reason }}, {{ $value | humanize }} lines per second. Raise the matching limit in settings.limits_config, or reduce what the senders ship.";
    };
    LokiRequestErrors = {
      expr = "${failedRequests} / ${allRequests} > ${toString config.metrics.requestErrorRatio} and ${allRequests} > ${toString config.metrics.requestErrorMinRate}";
      "for" = "15m";
      severity = "warning";
      summary = "Loki answers many requests with a server error.";
      description = "{{ $value | humanizePercentage }} of the requests to ${the "{{ $labels.container }}"} on route {{ $labels.route }} have failed with a 5xx status for 15 minutes. Check the pods' logs for the route's errors.";
    };
    # A recovered panic is a single event; the 15-minute window keeps
    # the alert active for 15 minutes after it, so `for` is omitted.
    LokiPanics = {
      expr = "sum ${byComponent} (increase(loki_panic_total{${sel}}[15m])) > 0";
      severity = "warning";
      summary = "Loki recovered from a panic.";
      description = "A request made ${the "{{ $labels.container }}"} panic in the last 15 minutes, and that request failed. The pod's log holds the stack trace.";
    };
  }
  // lib.optionalAttrs watchesDisk {
    LokiDiskNearlyFull = {
      expr = "max ${byPod} (loki_ingester_wal_disk_usage_percent{${selOf "ingester"}}) > ${toString (fullAt - 0.1)}";
      "for" = "15m";
      severity = "warning";
      summary = "A Loki volume is nearly full.";
      description = "The volume of ${thePod} is {{ $value | humanizePercentage }} full. At ${percent fullAt} Loki refuses every push to it. ${diskAdvice}";
    };
  }
  // lib.optionalAttrs (watchesDisk && quorum > 1) {
    LokiPodDiskFull = {
      expr = "max ${byPod} (loki_ingester_wal_disk_usage_percent{${selOf "ingester"}}) >= ${toString fullAt}";
      "for" = "5m";
      severity = "warning";
      summary = "A Loki pod refuses pushes because its volume is full.";
      description = "The volume of ${thePod} is {{ $value | humanizePercentage }} full, at or above settings.ingester.wal.disk_full_threshold (${percent fullAt}), so that pod refuses every push. The other ingesters take writes while two of them can. ${diskAdvice}";
    };
  }
  # Chunks can reach the bucket while the index that finds them does
  # not; queries then miss those lines.
  // lib.optionalAttrs onBucket {
    LokiIndexUploadFailing = {
      expr = ''sum ${byInstance} (increase(loki_tsdb_shipper_tables_upload_operation_total{${sel},status="failure"}[15m])) > 0'';
      "for" = "15m";
      severity = "warning";
      summary = "Loki fails to upload its index to the bucket.";
      description = "Uploads of index tables from ${the "ingester"} to the bucket have failed for 15 minutes. Queries can miss logs whose index tables have not been uploaded, and losing a volume claim before an upload succeeds makes those logs unrecoverable. Check the pods' logs for \"failed to upload\" and ${checkStore}.";
    };
  }
  // lib.optionalAttrs retentionEnabled {
    LokiRetentionStale = {
      expr = noSuccessFor "loki_compactor_apply_retention_operation_total" retentionAge;
      "for" = "15m";
      severity = "warning";
      summary = "Loki has not applied retention recently.";
      description = "No retention run has completed on ${the "compactor"} in ${retentionAge}, so Loki deletes no expired logs, and the logs in ${store} keep growing. Check its log for \"failed to apply retention\".";
    };
  }
  # Each pod with an ingester ring client reports the ingesters it sees. One
  # that is missing, or one cut off from the others after a network split,
  # leaves fewer than run.
  // lib.optionalAttrs (ingesters > 1) {
    LokiRingMembersMissing = {
      expr = ''min ${byPod} (loki_ring_members{${sel},name="ingester",state="ACTIVE"}) < ${toString ingesters}'';
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ring has fewer ingesters than it should.";
      description = "For 15 minutes ${thePod} has seen {{ $value }} active ingesters in its ring, of ${toString ingesters}. ${
        if quorum > 1 then
          "A push needs two of the three ingesters that hold its stream, so one more lost ingester refuses pushes."
        else
          "Streams on a missing ingester take no pushes."
      } Check that every pod that runs an ingester is up, and read the pods' logs for memberlist errors.";
    };
  }
  # Loki labels the ruler's metrics with the tenant: `user` on the rule and
  # notifier metrics, `tenant` on the remote-write ones.
  // lib.optionalAttrs rulesOn {
    LokiRuleEvaluationFailing = {
      expr = "sum by (${instanceLabels}, user, rule_group) (increase(loki_prometheus_rule_evaluation_failures_total{${sel}}[15m])) > 0";
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ruler is failing to evaluate rules.";
      description = "Evaluations of the rules in group {{ $labels.rule_group }} for tenant {{ $labels.user }} have failed on ${the "ruler"} for 15 minutes. Alerts in that group will not fire and recording rules will not write metrics. Check the pods' logs for evaluation errors, such as invalid LogQL queries or exceeded query limits.";
    };
  }
  // lib.optionalAttrs (rulesOn && (merged.ruler.remote_write.enabled or false) == true) {
    LokiRulerRemoteWriteBehind = {
      expr = "max by (${instanceLabels}, tenant, remote_name) (loki_ruler_wal_prometheus_remote_storage_highest_timestamp_in_seconds{${sel}} - ignoring (remote_name, url) group_right loki_ruler_wal_prometheus_remote_storage_queue_highest_sent_timestamp_seconds{${sel}}) > 600";
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ruler is falling behind on remote write.";
      description = "Recorded metrics for tenant {{ $labels.tenant }} are {{ $value | humanizeDuration }} behind on their way from ${the "ruler"} to {{ $labels.remote_name }}, leaving gaps in dashboards and alerts that query those series. Check the pods' logs for \"Failed to send batch\" and verify that the remote-write endpoint is reachable.";
    };
  };
}
