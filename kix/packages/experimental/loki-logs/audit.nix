# The loki-logs audit agent: `<name>-audit` on control-plane nodes,
# shipping the API server's audit log as the stream
# `{job="k8s-audit", node="<node>"}`.
#
# It tails the file kube-apiserver's `--audit-log-path` flag names, and the
# files kube-apiserver rotates it to (`<stem>-<time><ext>` in the same
# directory). Each line ships as written, timed by the event's
# `stageTimestamp`. Only control-plane nodes have the file, and its
# directory should not be created on other nodes, so the agent is a
# DaemonSet of its own on nodes with the
# `node-role.kubernetes.io/control-plane` label, which kubeadm, k3s, and
# RKE2 set. Audit events can hold request metadata such as user names and
# object names. The package sends them only to Loki, and
# `apiServerAudit.settings` can add sinks.
#
# The agent mounts the whole directory that holds the audit log, so the
# path must be in a directory for logs, which the build checks.
#
# Alerts: `LokiLogsAuditErrors`, `LokiLogsAuditDiscarded`, and
# `LokiLogsAuditSilent` when an audit agent sent nothing for 15 minutes.
#
# Limits: a managed control plane has no control-plane node, so the agent
# is refused there. On its first start, and after a long outage, it reads
# the rotated files too, up to six days back, oldest file first, so each
# node's stream stays in time order as Loki requires. On kind, that first
# read met Loki's default ingestion rate limit, and Vector retried each
# refused batch and lost none. With kube-apiserver's
# `--audit-log-compress`, rotated files end in `.gz`, which the agent does
# not read, so lines still unread when a file is compressed are lost. Loki
# refuses a line longer than its `max_line_size` (256 KB by default), so
# the agent drops a longer line as it reads it. An audit event for a large
# request at the `Request` or `RequestResponse` level can pass that size.
{
  lib,
  vectorAgent,
  hostAgent,
  name,
}:
let
  agentName = "${name}-audit";

  # Return whether `path` names a file in a directory for logs, so the
  # mount of that directory cannot reach configuration or credentials.
  pathIsSafe =
    path:
    let
      parts = lib.tail (lib.splitString "/" path);
      dirParts = lib.init parts;
    in
    !(builtins.any (
      p:
      builtins.elem p [
        ""
        "."
        ".."
      ]
    ) parts)
    && (
      builtins.elem (lib.last dirParts) [
        "log"
        "logs"
        "audit"
      ]
      || lib.hasPrefix "/var/log/" path
    );

  # kube-apiserver rotates `<stem><ext>` to `<stem>-<time><ext>` in the
  # same directory (lumberjack's backupName).
  includeOf =
    path:
    let
      base = baseNameOf path;
      split = builtins.match "(.+)(\\.[^.]+)" base;
      rotated = if split == null then "${base}-*" else "${builtins.head split}-*${lib.last split}";
    in
    [
      path
      "${dirOf path}/${rotated}"
    ];
in
{
  options = {
    enabled = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Run a `<name>-audit` DaemonSet on each control-plane node to ship
        the Kubernetes API server audit log to Loki as
        `{job="k8s-audit", node="<node>"}`. Each audit event is sent as
        `kube-apiserver` wrote it. Requires `apiServerAudit.path`, and
        cannot be enabled when
        `cluster.capabilities.managedControlPlane = true` because managed
        Kubernetes providers do not expose control-plane nodes in the
        cluster.
      '';
    };

    path = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "/.+/[^/]+");
      default = null;
      example = "/var/lib/rancher/rke2/server/logs/audit.log";
      description = ''
        Path to the API server audit log file on control-plane nodes,
        matching `kube-apiserver`'s `--audit-log-path` flag. Required when
        `apiServerAudit.enabled` is `true`. For example, RKE2 writes to
        `/var/lib/rancher/rke2/server/logs/audit.log`, and kubeadm writes to
        the path configured in `apiServer.extraArgs`. The agent reads this
        file and its rotated backups, and mounts the parent directory
        read-only. Because the whole parent directory is mounted, the path
        cannot contain `.`, `..`, or empty segments, and its parent
        directory must be named `log`, `logs`, or `audit`, or live under
        `/var/log`. Ensure your `--audit-policy-file` actually records
        events (for example, RKE2's default CIS profile policy records
        nothing).
      '';
    };

    settings = hostAgent.settingsOption ''
      Extra Vector configuration for the audit agents, merged into the
      package defaults (sources `api_server_audit` and `internal_metrics`,
      transform `api_server_audit_time`, and sinks `loki` and `metrics`).
      Set a key to `null` to remove a package default. Kix locks the same
      sink, metrics, and `data_dir` keys as in `settings`, plus
      `sources.api_server_audit.type`, `sources.api_server_audit.oldest_first`,
      and `sources.api_server_audit.include` (set by `apiServerAudit.path`).
    '' { sinks.loki.tenant_id = "team-a"; };
  };

  # Return the agent's parts, or none when `apiServerAudit.enabled` is
  # false.
  parts =
    {
      scope,
      self,
      config,
      clusterConfig,
      lokiUrl,
      withPriorityClass,
    }:
    let
      audit = config.apiServerAudit;

      path =
        if (clusterConfig.cluster.capabilities.managedControlPlane or null) == true then
          scope.fail {
            option = "apiServerAudit.enabled";
            clusterOption = "cluster.capabilities.managedControlPlane";
            message = "apiServerAudit.enabled is true while cluster.capabilities.managedControlPlane is true. On a managed control plane, the provider runs kube-apiserver outside the cluster, so DaemonSet \"${agentName}\" has no control-plane nodes to read an audit log file from. Kix stopped the build.";
            fix = "Set apiServerAudit.enabled = false (or remove it) and collect API server audit logs through your Kubernetes provider instead. If this cluster runs its own control-plane nodes, set cluster.capabilities.managedControlPlane = false.";
          }
        else if audit.path == null then
          scope.fail {
            option = "apiServerAudit.path";
            message = "apiServerAudit.enabled is true, so DaemonSet \"${agentName}\" needs apiServerAudit.path, which is unset. Kix stopped the build.";
            fix = "Enable kube-apiserver audit logging with --audit-policy-file and --audit-log-path, then set apiServerAudit.path to that file path (such as \"/var/log/kubernetes/audit/audit.log\"), or set apiServerAudit.enabled = false.";
          }
        else if !(pathIsSafe audit.path) then
          scope.fail {
            option = "apiServerAudit.path";
            message = "apiServerAudit.path \"${audit.path}\" is not in a dedicated log directory. DaemonSet \"${agentName}\" mounts the parent directory of apiServerAudit.path read-only, so the path cannot contain \".\", \"..\", or empty segments, and its parent directory must be named \"log\", \"logs\", or \"audit\", or live under /var/log. Kix stopped the build.";
            fix = "Write the audit log to a dedicated log directory: point kube-apiserver's --audit-log-path and apiServerAudit.path to a path such as \"/var/log/kubernetes/audit/audit.log\".";
          }
        else
          audit.path;

      settings =
        vectorAgent.mergeConfig
          {
            inherit scope;
            sink = "loki";
            option = "apiServerAudit.settings";
            locked = hostAgent.lockedSource "api_server_audit" [
              {
                key = "include";
                use = "apiServerAudit.path";
              }
              "oldest_first"
            ];
          }
          (lib.recursiveUpdate vectorAgent.agentConfig {
            sources.api_server_audit = {
              type = "file";
              include = includeOf path;
              ignore_older_secs = hostAgent.maxAgeSecs;
              # Loki refuses a line more than an hour behind the newest
              # line of its stream. Vector reads a little of every file in
              # turn unless told to drain the oldest first, so after an
              # outage the rotated files' lines would arrive behind
              # audit.log's and be lost.
              oldest_first = true;
              # Loki's default max_line_size, 256 KB. Vector's default,
              # 100 KB, would drop audit lines Loki accepts.
              max_line_bytes = 256 * 1024;
            };
            # The event's own time, so lines read late keep it. A line that
            # is not an audit event ships at the time it was read.
            transforms.api_server_audit_time = {
              type = "remap";
              inputs = [ "api_server_audit" ];
              source = ''
                event, err = parse_json(.message)
                if err == null {
                  time, err = parse_timestamp(event.stageTimestamp, format: "%+")
                  if err == null {
                    .timestamp = time
                  }
                }
              ''
              + hostAgent.hostEvent;
            };
            sinks.loki = hostAgent.hostSink lokiUrl [ "api_server_audit_time" ] "text" "k8s-audit";
          })
          audit.settings;
    in
    lib.optionalAttrs audit.enabled (
      hostAgent.parts {
        inherit
          scope
          self
          config
          withPriorityClass
          agentName
          settings
          ;
        key = "audit";
        inherit (config) image;
        hostDir = dirOf path;
        placement.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
          {
            matchExpressions = [
              {
                key = "node-role.kubernetes.io/control-plane";
                operator = "Exists";
              }
            ];
          }
        ];
      }
    );

  monitor = hostAgent.monitor {
    enabled = config: config.apiServerAudit.enabled;
    key = "audit";
    inherit agentName;
    alerts =
      scope:
      hostAgent.agentAlerts {
        inherit scope name;
        prefix = "LokiLogsAudit";
        service = "${agentName}-metrics";
        components = [
          "api_server_audit"
          "api_server_audit_time"
          "loki"
        ];
        what = "API audit";
      }
      // {
        # Per pod, so one silent node of several shows. A pod that leaves
        # takes its series with it, so a rolling update does not fire it,
        # and absent() covers no pod reporting at all. absent() keeps the
        # selector's equality labels.
        LokiLogsAuditSilent =
          let
            sel = ''namespace="${scope.namespaceName}",service="${agentName}-metrics",component_id="loki"'';
          in
          {
            expr = "sum by (namespace, service, pod) (increase(vector_component_sent_events_total{${sel}}[15m])) == 0 or absent(vector_component_sent_events_total{${sel}})";
            "for" = "5m";
            severity = "critical";
            summary = "No API server audit events are reaching Loki.";
            description = "{{ if $labels.pod }}Audit agent pod {{ $labels.pod }} (${scope.namespaceName}/${name}) has not sent any API server audit events{{ else }}No audit agent pod for ${scope.namespaceName}/${name} has sent any API server audit events{{ end }} to Loki in the last 15 minutes, so audit events may be missing. Check that apiServerAudit.path matches kube-apiserver's --audit-log-path, the audit policy records events, and the agent can reach Loki. Inspect the pods with `kubectl get pods -n ${scope.namespaceName} -l app.kubernetes.io/name=${agentName}` and check their logs.";
          };
      };
  };
}
