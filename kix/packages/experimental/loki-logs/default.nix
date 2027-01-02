# loki-logs: every pod's logs into Loki, shipped by a Vector agent on every
# node, and optionally the nodes' login and privilege events and the API
# server's audit log.
#
# A DaemonSet tails the kubelet's pod log files and pushes each line to the
# Loki instance it depends on, labelled with `namespace`, `pod`,
# `container`, `node`, and `stream`. Files not written for six days are not
# read, since Loki rejects lines older than its 168-hour default.
#
#   instances.logging.loki-logs.package = packages.experimental.loki-logs;
#
# Without a `loki` instance in the namespace, auto-instantiation from
# `availablePackages` adds one, and that Loki needs a `storage` claim.
#
# Dependencies:
#   loki (required)           a Loki that meets kix.contracts.loki. The
#                             agents push to `out.pushUrl`, or to
#                             `out.serviceUrl` when the provider leaves
#                             `pushUrl` out.
#   priorityClass (optional)  a priority-class instance; the pods run at
#                             its class, and the DaemonSets are ordered
#                             after it. Connect it with deps.priorityClass = ref.<ns>.<name>.
#   prometheus (optional)     ServiceMonitors on Vector's own metrics, and
#                             the host agents' alerts
#
# Security logging standards ask for host login events and API audit
# events, kept longer than application logs. `hostAuth` (host-auth.nix) and
# `apiServerAudit` (audit.nix) each add a host agent that ships one of them
# as its own Loki stream, `{job="host-auth"}` or `{job="k8s-audit"}`.
# host-agent.nix holds what the two share.
#
# Tenants: when the provider's `out.tenants.enabled` is true, Loki refuses
# a push without a tenant, so the build refuses each agent that is on and
# names none in its `sinks.loki.tenant_id` (`settings`, `hostAuth.settings`,
# `apiServerAudit.settings`). A provider that leaves `tenants` out may want
# a tenant or not, so an agent then sends its own when it sets one, and
# none otherwise.
#
# The agents run as uid 0 and mount host paths, so the cluster approves
# each path in the instance's `approve.hostPath`, and the namespace runs at
# the `privileged` Pod Security level. Every agent mounts its read
# positions, /var/lib/vector/<namespace>.<DaemonSet name>, writable. The
# pod log agent mounts the node's /var/log read-only, and each host agent
# the one directory it reads. The agents tolerate every taint.
#
# `out`:
#   out.metricsUrl  every pod log agent's Prometheus endpoint, through the
#                   headless metrics Service (root). The host agents have
#                   their own Services, `<name>-host-auth-metrics` and
#                   `<name>-audit-metrics`.
#   out.version     the Vector version `image.tag` names
#
# Labels from pods: Vector attaches the labels and annotations of the pod, its
# namespace, or its node to each line only when `settings` names the field, such
# as `sinks.loki.labels.app = "{{ kubernetes.pod_labels.app }}"`.
# ../clickhouse-logs/vector-agent.nix says why.
#
# Escape hatches: `settings`, `hostAuth.settings`, and
# `apiServerAudit.settings` (Vector's own config, merged over the
# package's; a null removes an unlocked key), `extraArgs`, `env`, and the
# instance's `partsOverlays` for tolerations, the audit agent's node
# affinity, extra volumes and the rest.
#
# Limits: after a hard kill, a few pod log lines can be lost or arrive twice
# (../clickhouse-logs/vector-agent.nix). Each host agent's file lists its own
# limits. The Vector agent itself
# (options, pod spec, RBAC, health check, supported Kubernetes versions,
# and upgrade notes) comes from ../clickhouse-logs/vector-agent.nix, which
# clickhouse-logs shares. With `healthCheck.enabled`, the deploy waits until
# the pod log agents' sink sent events, and fails when any agent's Loki sink
# reports errors. The host agents need not send anything, because their
# sources can be quiet for long. The check runs again when any agent's
# DaemonSet changes.

{
  scope,
  lib,
  kix,
}:
let
  name = scope.instanceName;
  vectorAgent = import ../clickhouse-logs/vector-agent.nix { inherit lib kix; };
  hostAgent = import ./host-agent.nix { inherit lib kix vectorAgent; };
  hostAuth = import ./host-auth.nix {
    inherit
      lib
      kix
      vectorAgent
      hostAgent
      name
      ;
  };
  audit = import ./audit.nix {
    inherit
      lib
      vectorAgent
      hostAgent
      name
      ;
  };
in
{
  meta = {
    inherit (vectorAgent) version k8s;
    description = "Vector DaemonSets that ship pod logs, and optionally host login events and API server audit logs, to Loki";
    owner = "platform";
  };

  deps.loki.contract = kix.contracts.loki;

  # A provider with tenants on refuses a push without X-Scope-OrgID, which
  # Vector's loki sink sends from `tenant_id`.
  assertions =
    { config, deps, ... }:
    let
      agents = [
        {
          option = "settings";
          settings = config.settings;
          on = true;
        }
        {
          option = "hostAuth.settings";
          settings = config.hostAuth.settings;
          on = config.hostAuth.enabled;
        }
        {
          option = "apiServerAudit.settings";
          settings = config.apiServerAudit.settings;
          on = config.apiServerAudit.enabled;
        }
      ];
      untenanted = builtins.filter (
        a: a.on && builtins.match ".+" (toString (a.settings.sinks.loki.tenant_id or "")) == null
      ) agents;
    in
    lib.optionals (kix.contracts.loki.helpers.tenantsEnabled (deps.loki or null) == true) (
      map (a: {
        assertion = false;
        option = "${a.option}.sinks.loki.tenant_id";
        dependency = "loki";
        message = "${a.option}.sinks.loki.tenant_id is not set, but deps.loki requires a tenant ID on every log push (out.tenants.enabled = true). Without a tenant ID, Loki rejects all logs from this agent.";
        fix = "Set ${a.option}.sinks.loki.tenant_id to a Loki tenant ID, or set tenants.enabled = false on the Loki instance, which hides the logs it already holds (with a bucket, Loki's bucket-guard init container refuses the change, and its log gives the steps).";
      }) untenanted
    );

  options = vectorAgent.options // {
    settings =
      hostAgent.settingsOption
        ''
          Extra Vector configuration for the pod log agents, merged into the
          package defaults (sources `kubernetes_logs` and `internal_metrics`,
          and sinks `loki` and `metrics`). Set a key to `null` to remove a
          package default, such as an entry in `sinks.loki.labels`. Kix locks
          `sinks.loki.endpoint` (set from `deps.loki`), `sinks.loki.type`,
          `sinks.metrics.type`, `sinks.metrics.inputs`,
          `sinks.metrics.address`, `sources.internal_metrics.type`, and
          `data_dir` so the probes, metrics Service, and health check keep
          working. Overriding a locked key or replacing one of its parent
          keys fails the build.

          ${vectorAgent.killNote}''
        {
          sinks.loki.tenant_id = "team-a";
          sources.kubernetes_logs.extra_namespace_label_selector = "logs!=off";
        };

    hostAuth = hostAuth.options;
    apiServerAudit = audit.options;

    metrics = kix.options.monitor;
    healthCheck = kix.options.healthCheck;
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        scope,
        kix,
        loki,
        priorityClass ? null,
        ...
      }:
      let
        lokiUrl = loki.out.pushUrl or loki.out.serviceUrl;

        withPriorityClass =
          spec:
          spec
          // lib.optionalAttrs (priorityClass != null) {
            priorityClassName = priorityClass.out.name;
          };

        mergedSettings =
          vectorAgent.mergeConfig
            {
              inherit scope;
              sink = "loki";
            }
            (lib.recursiveUpdate (vectorAgent.baseConfig { inherit (config) settings; }) {
              # A file not written for six days holds only lines Loki rejects,
              # so it is not read.
              sources.kubernetes_logs.ignore_older_secs = hostAgent.maxAgeSecs;
              # The labels are fields every kubernetes_logs event has. A
              # template that fails to render is a sink error, so no label
              # reads an optional pod label.
              sinks.loki = hostAgent.lokiSink lokiUrl [ "kubernetes_logs" ] "text" {
                namespace = "{{ kubernetes.pod_namespace }}";
                pod = "{{ kubernetes.pod_name }}";
                container = "{{ kubernetes.container_name }}";
                node = "{{ kubernetes.pod_node_name }}";
                stream = "{{ stream }}";
              };
            })
            config.settings;
      in
      {
        configMap = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-config";
          data.${vectorAgent.configFile} = builtins.toJSON mergedSettings;
        };

        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
        };

        configMount = kix.mount.configMap self.configMap {
          mountPath = vectorAgent.configDir;
          readOnly = true;
        };

        daemonSet =
          {
            inherit name;
            spec = vectorAgent.rollout // {
              selector.matchLabels = scope.selectorLabels;
              template = {
                metadata.annotations."checksum/config" = self.configMap.out.contentHash;
                spec = withPriorityClass (
                  vectorAgent.podSpec {
                    inherit
                      scope
                      name
                      config
                      self
                      ;
                  }
                );
              };
            };
          }
          |> kix.withMounts [ self.configMount ]
          |> scope.mkDaemonSet;

        # Headless, so the health check reaches every agent. It is the
        # root, and renders without a prometheus dependency.
        service =
          self.daemonSet
          |> kix.service.fromWorkload {
            name = "${name}-metrics";
            # The name label of its pods. The other agents' Services carry
            # theirs, so each ServiceMonitor selects one Service.
            labels."app.kubernetes.io/name" = name;
            spec.clusterIP = "None";
          }
          |> scope.mkResource;

        root = {
          resource = self.service;
          # The host agents are part of a ready instance too.
          requires = [
            (self.hostAuthService or null)
            (self.auditService or null)
          ];
          out = {
            metricsUrl = "${self.service.out.url { }}/metrics";
            version = kix.image.version config.image;
          };
        };
      }
      // vectorAgent.rbac { inherit scope self name; }
      // hostAuth.parts {
        inherit
          scope
          self
          config
          lokiUrl
          withPriorityClass
          ;
      }
      // audit.parts {
        inherit
          scope
          self
          config
          clusterConfig
          lokiUrl
          withPriorityClass
          ;
      }
    )

    (kix.monitor {
      service = "service";
      port = "metrics";
    })

    hostAuth.monitor
    audit.monitor

    # The host agents' sources can be quiet for long, so their sinks are
    # checked for errors only.
    (vectorAgent.healthCheck {
      sink = "loki";
      quietAgents =
        { self, ... }:
        map
          (key: {
            sink = "loki";
            service = self."${key}Service";
            workload = self."${key}DaemonSet";
          })
          (
            builtins.filter (key: self ? "${key}Service") [
              "hostAuth"
              "audit"
            ]
          );
    })
  ];
}
