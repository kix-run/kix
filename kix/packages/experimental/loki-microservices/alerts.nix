# The loki-microservices package's monitoring: one PodMonitor over every
# Loki component, and its alert rules through kix.alerts. Each component's
# container is named after it, so the `container` label of a series names
# the component that reported it. The alerts that both Loki packages have
# come from ../loki/shared-alerts.nix.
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
  shared = import ../loki/shared-alerts.nix { inherit lib kix; } {
    inherit
      scope
      config
      merged
      sel
      instance
      thePod
      ingesters
      quorum
      ;
    onBucket = true;
    selOf = of;
    the = component: "the ${component} component of ${instance}";
    instanceLabels = "namespace, job";
    componentLabels = "namespace, job, container";
    podLabels = "namespace, job, container, pod";
  };
  inherit (shared)
    fullAt
    percent
    diskAdvice
    rulesOn
    ;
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

  alerts =
    shared.alerts
    // {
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
    }
    // lib.optionalAttrs shared.watchesDisk {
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
    // lib.optionalAttrs (memoryTerms != [ ]) {
      LokiMemoryNearLimit = {
        expr = lib.concatMapStringsSep " or " (t: "${t} > 0.9") memoryTerms;
        "for" = "15m";
        severity = "warning";
        summary = "A Loki pod is near its memory limit.";
        description = "${ThePod} uses {{ $value | humanizePercentage }} of its memory limit. A querier past it is killed in the middle of its queries; an ingester replays its write-ahead log on restart. Raise resources.limits.memory of that component.";
      };
    }
    # Each ruler runs its own share of the rule groups, so one that found
    # no Alertmanager drops its share however many the others found.
    // lib.optionalAttrs shared.sendsAlerts {
      LokiRulerNoAlertmanager = {
        expr = "min by (namespace, job, pod, user) (loki_prometheus_notifications_alertmanagers_discovered{${sel}}) == 0";
        "for" = "15m";
        severity = "warning";
        summary = "Loki's ruler has discovered no Alertmanager endpoints.";
        description = "Ruler {{ $labels.pod }} of ${instance} has discovered no Alertmanager endpoints for tenant {{ $labels.user }} for 15 minutes, so firing alerts are being dropped. Check its log for \"Error refreshing DNS targets\" and verify that the Alertmanager pods are Ready.";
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
