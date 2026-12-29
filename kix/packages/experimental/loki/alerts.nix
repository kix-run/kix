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
  inherit (rendered) replicas;
  # With several replicas a pod's own failure is the alert's subject, so
  # the rules about one pod keep its `pod` label.
  perPod = if replicas > 1 then "by (namespace, service, pod)" else by;
  thePod = if replicas > 1 then "pod {{ $labels.pod }} of ${instance}" else instance;
  ThePod = if replicas > 1 then "Pod {{ $labels.pod }} of ${instance}" else instance;
  shared = import ./shared-alerts.nix { inherit lib kix; } {
    inherit
      scope
      config
      sel
      instance
      thePod
      ;
    inherit (rendered) merged;
    onBucket = rendered.bucket != null;
    selOf = _: sel;
    the = _: instance;
    instanceLabels = "namespace, service";
    componentLabels = "namespace, service";
    podLabels = "namespace, service${lib.optionalString (replicas > 1) ", pod"}";
    ingesters = replicas;
    quorum = if replicas > 1 then 2 else 1;
  };
  inherit (shared) fullAt percent diskAdvice;
  memoryLimit = config.resources.limits.memory or null;
  memoryBytes = if memoryLimit == null then null else kix.parseQuantity "memory" memoryLimit;
in
kix.monitor {
  service = "service";
  port = "http";
  alerts =
    shared.alerts
    // {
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
    // lib.optionalAttrs shared.watchesDisk {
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
            description = "${instance}'s volume is {{ $value | humanizePercentage }} full, at or above settings.ingester.wal.disk_full_threshold (${percent fullAt}), so Loki refuses every push and senders hold or drop the logs. ${diskAdvice}";
          };
    }
    # The alertmanager package's Service is found by DNS SRV record; a lookup
    # that fails leaves the ruler with no Alertmanager, and every alert is
    # dropped.
    // lib.optionalAttrs shared.sendsAlerts {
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
