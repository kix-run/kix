# The loki-microservices package's monitoring: one PodMonitor over every
# Loki component, and its alert rules through kix.alerts. Each component's
# container is named after it, so the `container` label of a series names
# the component that reported it. The thresholds come from
# ../loki/alert-settings.nix, which the loki package's rules read too.
#
# Alerts (PrometheusRule `<name>-alerts`):
#   LokiDown                      critical  no pod of the distributors,
#                                           queriers, query frontends, query
#                                           schedulers, or index gateways up,
#                                           or fewer ingesters than a push
#                                           needs (two of three)
#   LokiComponentDown             warning   no compactor, ruler, or pattern
#                                           ingester up
#   LokiPodDown                   warning   one pod down
#   LokiRingMembersMissing        warning   with three ingesters or more, a
#                                           pod sees fewer ACTIVE ingesters
#                                           than run
#   LokiIngestionRefusedDiskFull  critical  ingester volumes at
#                                           `ingester.wal.disk_full_threshold`:
#                                           two from three ingesters, else one
#   LokiPodDiskFull               warning   with three ingesters, one volume
#                                           at that threshold
#   LokiDiskNearlyFull            warning   an ingester volume 10 points below
#   LokiCompactionStale           warning   as in the loki package
#   LokiRetentionStale            warning   as in the loki package
#   LokiChunkFlushFailing         warning   most of an ingester's chunk writes
#                                           to the bucket fail for 30 minutes
#   LokiChunkFlushStuck           warning   some of them keep failing for 2
#                                           hours
#   LokiIndexUploadFailing        warning   index tables fail to reach the
#                                           bucket
#   LokiWALCheckpointFailing      warning   write-ahead log checkpoints fail
#   LokiDiscardingLogs            warning   lines dropped at a rate or stream
#                                           limit
#   LokiRequestErrors             warning   5xx share of a component's route
#                                           above `metrics.requestErrorRatio`
#   LokiPanics                    warning   a request panicked
#   LokiMemoryNearLimit           warning   a pod's resident memory above 90%
#                                           of its component's memory limit
#   LokiRuleEvaluationFailing     warning   with `rules`, as in the loki package
#   LokiRulerNoAlertmanager       warning   a ruler finds no Alertmanager
#   LokiRulerRemoteWriteBehind    warning   with recording rules
# The gateway serves no metrics. Its pods are left to the generic rules,
# and the health check reads Loki through it at each deploy.
{
  kix,
  name,
  renderConfig,
  # The labels every Loki component pod carries.
  ringMembers,
}:
{
  self,
  config,
  scope,
  lib,
  prometheus ? null,
  s3Bucket,
  alertmanager ? null,
  prometheusServer ? null,
  ...
}@args:
let
  ns = scope.namespaceName;
  podMonitorName = name;
  sel = ''namespace="${ns}",job="${ns}/${podMonitorName}"'';
  of = component: ''${sel},container="${component}"'';
  by = "by (namespace, job)";
  perPod = "by (namespace, job, container, pod)";
  instance = "Loki ${ns}/${name}";
  thePod = "pod {{ $labels.pod }} ({{ $labels.container }}) of ${instance}";
  ThePod = "Pod {{ $labels.pod }} ({{ $labels.container }}) of ${instance}";

  rendered = renderConfig {
    inherit
      config
      s3Bucket
      alertmanager
      prometheusServer
      ;
    inherit (self) memberlistService;
  };
  inherit (rendered) merged replicationFactor;
  derived = import ../loki/alert-settings.nix { inherit lib kix; } {
    inherit scope config merged;
    onBucket = true;
  };
  inherit (derived)
    walEnabled
    fullAt
    nearlyFullAt
    retentionEnabled
    percent
    diskAdvice
    compactionAge
    retentionAge
    rulesOn
    sendsAlerts
    writesRemote
    ;
  noSuccessFor = derived.noSuccessFor {
    sel = of "compactor";
    labels = [
      "namespace"
      "job"
    ];
  };

  flush = derived.chunkFlush {
    sel = of "ingester";
    by = perPod;
  };

  ingesters = config.ingester.replicas;
  # A push needs this many of the ingesters that hold its stream.
  quorum = if replicationFactor == 3 then 2 else 1;

  # Return the PromQL that holds while fewer than `need` pods of
  # `component` are up, or none is scraped at all.
  upBelow =
    component: need:
    "sum by (namespace, job, container) (up{${of component}}) < ${toString need} or absent(up{${of component}})";
  serving = [
    "distributor"
    "querier"
    "query-frontend"
    "query-scheduler"
    "index-gateway"
  ];
  background = [
    "compactor"
  ]
  ++ lib.optional rulesOn "ruler"
  ++ lib.optional config.patternIngester.enabled "pattern-ingester";

  # Each component's memory limit, where it has one.
  memoryLimits = lib.filterAttrs (_: v: v != null) {
    distributor = config.distributor.resources.limits.memory or null;
    ingester = config.ingester.resources.limits.memory or null;
    querier = config.querier.resources.limits.memory or null;
    query-frontend = config.queryFrontend.resources.limits.memory or null;
    query-scheduler = config.queryScheduler.resources.limits.memory or null;
    index-gateway = config.indexGateway.resources.limits.memory or null;
    compactor = config.compactor.resources.limits.memory or null;
    ${if rulesOn then "ruler" else null} = config.ruler.resources.limits.memory or null;
    ${if config.patternIngester.enabled then "pattern-ingester" else null} =
      config.patternIngester.resources.limits.memory or null;
  };
  memoryTerms = lib.mapAttrsToList (
    component: limit:
    "max ${perPod} (process_resident_memory_bytes{${of component}}) / ${toString (kix.parseQuantity "memory" limit)}"
  ) memoryLimits;

  requests =
    filter:
    "sum by (namespace, job, container, route) (rate(loki_request_duration_seconds_count{${sel}${filter}}[5m]))";
  failed = requests '',status_code=~"5.."'';
  total = requests "";

  alerts = {
    LokiDown = {
      expr =
        lib.concatMapStringsSep " or " (c: "(${upBelow c 1})") serving
        + " or (${upBelow "ingester" quorum})";
      "for" = "10m";
      severity = "critical";
      summary = "Loki is down.";
      description = "${instance} has had too few {{ $labels.container }} pods up for 10 minutes: no distributor means no push, fewer than ${toString quorum} ingester${
        lib.optionalString (quorum > 1) "s"
      } refuse every push, and no querier, query frontend, query scheduler, or index gateway fails every query. Check the component's workload and its pods' events.";
    };
    LokiComponentDown = {
      expr = lib.concatMapStringsSep " or " (c: "(${upBelow c 1})") background;
      "for" = "15m";
      severity = "warning";
      summary = "A Loki component has no pod up.";
      description = "No {{ $labels.container }} pod of ${instance} has been up for 15 minutes. Without the compactor nothing compacts, retention waits, and delete requests are refused; without a ruler no rule runs; without a pattern ingester Grafana finds no log patterns. Pushes and queries go on. Check the component's StatefulSet and its pods' events.";
    };
    LokiPodDown = {
      expr = "max ${perPod} (up{${sel}}) == 0";
      "for" = "10m";
      severity = "warning";
      summary = "A Loki pod is down.";
      description = "Prometheus has found ${thePod} down for 10 minutes. The component's other pods take its work, where it has others. Check the pod's events and log.";
    };
    LokiCompactionStale = {
      expr = noSuccessFor "loki_boltdb_shipper_compact_tables_operation_total" compactionAge;
      "for" = "15m";
      severity = "warning";
      summary = "Loki has not compacted its index recently.";
      description = "The compactor of ${instance} has completed no index compaction in ${compactionAge}. Queries slow down as index files accumulate. Check its log for \"failed to run compaction\".";
    };
    LokiChunkFlushFailing = {
      expr = flush.mostFail;
      "for" = "30m";
      severity = "warning";
      summary = "Loki fails to flush chunks to storage.";
      description = "For 30 minutes more than half of the chunk writes to the bucket have failed on ${thePod}, {{ $value | humanizePercentage }} now. Loki tries them again. Until they succeed the chunks stay in memory and in the write-ahead log, so memory use grows. Check the pod's log for \"failed to flush\" and verify that the S3 endpoint is reachable and the bucket credentials have write access.";
    };
    # A chunk the bucket always refuses fails among many that succeed.
    LokiChunkFlushStuck = {
      expr = flush.anyFails;
      "for" = "2h";
      severity = "warning";
      summary = "Loki keeps failing to flush some chunks.";
      description = "Chunk writes to the bucket have kept failing for 2 hours on ${thePod}, {{ $value | printf \"%.0f\" }} in the last 15 minutes. Either the bucket refuses the same chunk every time, or it fails often. A refused chunk exists only in the ingesters that hold it, in memory and in the write-ahead log. Compare the labels in the pod's \"failed to flush\" log lines: the same stream again and again means a refused chunk, and the line gives the bucket's reason.";
    };
    LokiIndexUploadFailing = {
      expr = ''sum ${by} (increase(loki_tsdb_shipper_tables_upload_operation_total{${sel},status="failure"}[15m])) > 0'';
      "for" = "15m";
      severity = "warning";
      summary = "Loki fails to upload its index to the bucket.";
      description = "The ingesters of ${instance} have failed to upload index tables to the bucket for 15 minutes. Queries can miss logs whose index tables have not been uploaded, and losing an ingester's claim before an upload succeeds makes those logs unrecoverable. Check the ingesters' logs for \"failed to upload\" and verify that the S3 endpoint is reachable and the bucket credentials have write access.";
    };
    LokiWALCheckpointFailing = {
      expr = "sum ${by} (increase(loki_ingester_checkpoint_creations_failed_total{${sel}}[15m])) > 0";
      "for" = "15m";
      severity = "warning";
      summary = "Loki fails to checkpoint its write-ahead log.";
      description = "The ingesters of ${instance} have failed to write a write-ahead log checkpoint for 15 minutes. The log grows, and the next restart replays more of it. Check the ingesters' volumes and logs.";
    };
    LokiDiscardingLogs = {
      expr = ''sum by (namespace, job, reason) (rate(loki_discarded_samples_total{${sel},reason=~"rate_limited|per_stream_rate_limit|stream_limit"}[5m])) > 0'';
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
      description = "{{ $value | humanizePercentage }} of the requests the {{ $labels.container }} pods of ${instance} serve on route {{ $labels.route }} have failed with a 5xx status for 15 minutes. Check those pods' logs for the route's errors.";
    };
    # A recovered panic is a single event; the 15-minute window keeps
    # the alert active for 15 minutes after it, so `for` is omitted.
    LokiPanics = {
      expr = "sum by (namespace, job, container) (increase(loki_panic_total{${sel}}[15m])) > 0";
      severity = "warning";
      summary = "Loki recovered from a panic.";
      description = "A {{ $labels.container }} pod of ${instance} panicked while serving a request in the last 15 minutes and failed that request. The pod's log holds the stack trace.";
    };
  }
  // lib.optionalAttrs (ingesters > 1) {
    # Each pod with an ingester ring client reports the ingesters it sees.
    # One cut off from the others after a network split sees fewer.
    LokiRingMembersMissing = {
      expr = ''min ${perPod} (loki_ring_members{${sel},name="ingester",state="ACTIVE"}) < ${toString ingesters}'';
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ring has fewer ingesters than run.";
      description = "For 15 minutes ${thePod} has seen {{ $value }} active ingesters in its ring, of ${toString ingesters}. ${
        if quorum > 1 then
          "A push needs two of the three ingesters that hold its stream, so one more lost ingester refuses pushes."
        else
          "Streams on a missing ingester take no pushes."
      } Check that every ingester runs, and read the pods' logs for memberlist errors.";
    };
  }
  # Loki updates loki_ingester_wal_disk_usage_percent only while
  # disk_full_threshold is above 0.
  // lib.optionalAttrs (walEnabled && fullAt > 0) {
    LokiDiskNearlyFull = {
      expr = "max ${perPod} (loki_ingester_wal_disk_usage_percent{${of "ingester"}}) > ${toString nearlyFullAt}";
      "for" = "15m";
      severity = "warning";
      summary = "A Loki ingester's volume is nearly full.";
      description = "The volume of ${thePod} is {{ $value | humanizePercentage }} full; at ${percent fullAt} that ingester refuses every push. ${diskAdvice}";
    };
    LokiIngestionRefusedDiskFull = {
      expr = "count ${by} (loki_ingester_wal_disk_usage_percent{${of "ingester"}} >= ${toString fullAt}) >= ${toString quorum}";
      "for" = "5m";
      severity = "critical";
      summary = "Loki refuses pushes because ingester volumes are full.";
      description = "{{ $value }} ingester volumes of ${instance} are at or above settings.ingester.wal.disk_full_threshold (${percent fullAt}), so Loki refuses ${
        if ingesters == 1 || (quorum > 1 && ingesters == 3) then
          "every push"
        else if quorum > 1 then
          "the pushes of every stream two of them hold"
        else
          "the pushes of those ingesters' streams"
      }, and senders hold or drop the logs. ${diskAdvice}";
    };
  }
  // lib.optionalAttrs (walEnabled && fullAt > 0 && quorum > 1) {
    LokiPodDiskFull = {
      expr = "max ${perPod} (loki_ingester_wal_disk_usage_percent{${of "ingester"}}) >= ${toString fullAt}";
      "for" = "5m";
      severity = "warning";
      summary = "A Loki ingester refuses pushes because its volume is full.";
      description = "The volume of ${thePod} is {{ $value | humanizePercentage }} full, at or above settings.ingester.wal.disk_full_threshold (${percent fullAt}), so that ingester refuses every push. The others take writes while two of them can. ${diskAdvice}";
    };
  }
  // lib.optionalAttrs retentionEnabled {
    LokiRetentionStale = {
      expr = noSuccessFor "loki_compactor_apply_retention_operation_total" retentionAge;
      "for" = "15m";
      severity = "warning";
      summary = "Loki has not applied retention recently.";
      description = "The compactor of ${instance} has completed no retention run in ${retentionAge}, so it deletes no expired logs and the bucket keeps growing. Check its log for \"failed to apply retention\".";
    };
  }
  // lib.optionalAttrs (memoryTerms != [ ]) {
    LokiMemoryNearLimit = {
      expr = lib.concatMapStringsSep " or " (t: "${t} > 0.9") memoryTerms;
      "for" = "15m";
      severity = "warning";
      summary = "A Loki pod is near its memory limit.";
      description = "${ThePod} uses {{ $value | humanizePercentage }} of its memory limit. A querier past it is killed in the middle of its queries; an ingester replays its write-ahead log on restart. Raise resources.limits.memory of that component.";
    };
  }
  // lib.optionalAttrs rulesOn {
    LokiRuleEvaluationFailing = {
      expr = "sum by (namespace, job, user, rule_group) (increase(loki_prometheus_rule_evaluation_failures_total{${sel}}[15m])) > 0";
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ruler is failing to evaluate rules.";
      description = "The rulers of ${instance} have failed to evaluate rules in group {{ $labels.rule_group }} for tenant {{ $labels.user }} for 15 minutes. Alerts in that group will not fire and recording rules will not write metrics. Check the rulers' logs for evaluation errors, such as invalid LogQL queries or exceeded query limits.";
    };
  }
  # Each ruler runs its own share of the rule groups, so one that found
  # no Alertmanager drops its share however many the others found.
  // lib.optionalAttrs sendsAlerts {
    LokiRulerNoAlertmanager = {
      expr = "min by (namespace, job, pod, user) (loki_prometheus_notifications_alertmanagers_discovered{${sel}}) == 0";
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ruler has discovered no Alertmanager endpoints.";
      description = "Ruler {{ $labels.pod }} of ${instance} has discovered no Alertmanager endpoints for tenant {{ $labels.user }} for 15 minutes, so firing alerts are being dropped. Check its log for \"Error refreshing DNS targets\" and verify that the Alertmanager pods are Ready.";
    };
  }
  // lib.optionalAttrs writesRemote {
    LokiRulerRemoteWriteBehind = {
      expr = "max by (namespace, job, tenant, remote_name) (loki_ruler_wal_prometheus_remote_storage_highest_timestamp_in_seconds{${sel}} - ignoring (remote_name, url) group_right loki_ruler_wal_prometheus_remote_storage_queue_highest_sent_timestamp_seconds{${sel}}) > 600";
      "for" = "15m";
      severity = "warning";
      summary = "Loki's ruler is falling behind on remote write.";
      description = "The rulers of ${instance} are {{ $value | humanizeDuration }} behind on sending recorded metrics for tenant {{ $labels.tenant }} to {{ $labels.remote_name }}, leaving gaps in dashboards and alerts that query those series. Check the rulers' logs for \"Failed to send batch\" and verify that the remote-write endpoint is reachable.";
    };
  };
in
kix.alerts { inherit alerts; } args
// {
  podMonitor =
    if config.metrics.enabled && prometheus != null then
      prometheus.out.mkPodMonitor scope {
        name = podMonitorName;
        spec = {
          selector.matchLabels = ringMembers;
          podMetricsEndpoints = [
            (
              {
                port = "http";
                path = "/metrics";
              }
              // lib.optionalAttrs (config.metrics.interval != null) { inherit (config.metrics) interval; }
            )
          ];
        };
      }
    else
      null;
}
