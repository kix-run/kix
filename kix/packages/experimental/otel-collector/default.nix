# otel-collector: the OpenTelemetry Collector (contrib distribution), as a
# gateway Deployment or a node agent DaemonSet, with no operator and no CRDs.
#
# Installs the collector workload, a ConfigMap holding its configuration, a
# ServiceAccount, and a Service with the OTLP ports (gRPC 4317, HTTP 4318).
# The configuration is the package's pipeline with the instance's `settings`
# deep-merged over it:
#   - the `otlp` receiver on both ports;
#   - the `memory_limiter` processor at 80% of the container's memory limit,
#     and `batch`;
#   - the `health_check` extension on 13133, which the probes read;
#   - the collector's own metrics on 8888, while `metrics.enabled` is true;
#   - one pipeline per dependency and toggle below;
#   - the names of the sending pod on everything it receives, with
#     `kubernetesAttributes.enabled`.
# Evaluation fails when the merged configuration has no pipeline, because
# the collector refuses to start without one.
#
# Modes (`mode`):
#   deployment   a gateway. Replicas follow the cluster's availability level
#                (one at `none`, two above),
#                except with `events.enabled` or
#                `prometheusExporter.enabled`, below.
#   daemonset    an agent on every Linux node, tolerating every NoSchedule
#                taint. The Service sets `internalTrafficPolicy: Local`, so a
#                pod's telemetry goes to the agent on its own node, and a
#                node without a ready agent drops it.
#
# Dependencies:
#   otlp (optional)         an OTLP endpoint (`kix.contracts.experimental.otlpEndpoint`:
#                           `out.otlpGrpcUrl`, and `out.tls` when the
#                           endpoint serves TLS), such as a trace backend or
#                           another otel-collector. Adds the
#                           `otlp_grpc/traces` exporter and a `traces`
#                           pipeline from the `otlp` receiver. An instance
#                           the cluster aliases `otlp` binds it; otherwise
#                           wire one with `deps.otlp = ref.<ns>.<instance>`.
#                           Neither this package nor tempo answers `otlp` by
#                           default, so left unwired the dependency stays
#                           unbound and no traces pipeline is added.
#   otlpLogs (optional)     a Loki (`kix.contracts.loki`). Adds the
#                           `otlp_http/logs` exporter, which sends to
#                           Loki's own OTLP endpoint, and a `logs` pipeline
#                           from the `otlp` receiver. Wire it with
#                           `deps.otlpLogs = ref.<ns>.<instance>`: its name is
#                           not the contract's alias, so a Loki in the
#                           cluster does not bind it by itself. A Loki that
#                           requires a tenant needs
#                           `settings.exporters."otlp_http/logs".headers."X-Scope-OrgID"`.
#   priorityClass (optional)
#                           a priority-class instance; the pods run at its
#                           priority, and the workload is ordered after it.
#                           Wire it with
#                           `deps.priorityClass = ref.<ns>.<instance>`.
#   prometheus (optional)   a ServiceMonitor on the metrics ports and the
#                           alert below.
#
# Kubernetes names (`kubernetesAttributes.enabled`): the `k8s_attributes`
# processor finds the pod that sent the data and adds the pod's address and
# the names of its namespace, pod, Deployment, StatefulSet, DaemonSet, and
# node. It looks for the pod by the resource attribute `k8s.pod.ip` first,
# and by the address of the connection last. An agent adds `k8s.pod.ip`, so a
# gateway behind it still finds the sending pod. An agent without
# `kubernetesAttributes` adds nothing, and the gateway then takes the agent
# for the sender. A pod on the host network has its node's address, so it
# gets `k8s.pod.ip` and no names.
#   - Permissions: get, list, and watch on pods, and nothing else. The
#     processor reads the Deployment's name out of the ReplicaSet's.
#   - In `daemonset` mode each agent watches the pods of its own node.
#   - Each pipeline keeps its own list of the pods in memory.
#   - A pipeline in `settings` adds the names when its `processors` lists
#     `k8s_attributes`, before `batch`.
#   - The collector receives nothing until it has read the pods, so the first
#     data after a restart has the names too. While the API server does not
#     answer, a starting collector stays unready and its liveness probe
#     restarts it. To start without the names instead, set
#     `settings.processors.k8s_attributes.wait_for_metadata = false`.
#
# Metrics for Prometheus (`prometheusExporter.enabled`): a `metrics` pipeline
# from the `otlp` receiver to the `prometheus` exporter, which serves the
# received metrics on 8889 for a scrape, as the Service port `prometheus`.
# Every resource attribute becomes a label. Set
# `kubernetesAttributes.enabled` too, or two pods that send the same metric
# with the same attributes overwrite each other's value. In `deployment` mode
# this runs one pod. The exporter shows a series for 5 minutes after its last
# update, so with two pods, a sender that reconnects to the other pod would
# count twice for that time.
#
# Kubernetes events (`events.enabled`): a `k8s_objects` receiver watches
# core/v1 Events in every namespace, and a `logs/events` pipeline writes each
# watch notification as a line of OTLP JSON to the collector's stdout, where
# a pod log shipper (clickhouse-logs, loki-logs) collects it with the other
# pod logs. An Event is written when it is created and again each time it
# changes (its `count` rises); the deletion the API server sends when an
# Event's TTL expires is excluded (`exclude_watch_type`). `settings` may
# replace `receivers.k8s_objects.objects` to set `field_selector`,
# `namespaces`, or the watch types, as long as every entry watches core
# `events`, the only resource the package grants get, list, and watch on.
# Only `deployment` mode runs the receiver, at one replica, so one pod writes
# each notification; during a rolling update the old and new pod both watch
# for a few seconds and may both write it. Two instances with
# `events.enabled` each write every event; nothing refuses that.
#
# Minimal instance, forwarding traces to a backend in the cluster:
#
#   instances.observability.otel-collector = {
#     package = packages.experimental.otel-collector;
#     deps.otlp = ref.observability.tempo;
#   };
#
# `out`: `version`, the collector version `image.tag` names, `otlpGrpcUrl` and
# `otlpHttpUrl`, the Service's OTLP addresses
# (`http://<service fqdn>:4317` and `:4318`) for instrumented workloads, and
# `tls = false`. The collector opens the `otlp` receiver only when a
# pipeline lists it, so in an instance where none does (only
# `events.enabled`), reading either address fails evaluation naming the
# instance.
#
# Alerts, scoped to this instance's Service: no collector target has been
# scraped for 10 minutes (`OtelCollectorDown`, critical). One pod of several
# down, such as the agent on one node, is left to the generic `TargetDown`
# and the node alerts.
#
# Escape hatches: `settings` (the collector's configuration; the locked
# paths are listed in its description), `extraArgs`, `env`, and the
# instance's `partsOverlays`.
#
# Limits: the receivers serve plaintext; TLS on them needs a certificate
# mounted through `partsOverlays` and `settings`. A pipeline that pushes
# metrics goes in `settings`, and under default deny its egress needs a
# policy of the instance's own. The package renders no RBAC for the
# components that read more of the cluster (`k8s_cluster`, `k8s_events`,
# `kubelet_stats`), and mounts a ServiceAccount token only with
# `events.enabled` or `kubernetesAttributes.enabled`, so `settings` refuses
# them. A `kubelet_stats` with a certificate or login of its own is allowed.
# Running one of the others takes a `partsOverlays` entry that replaces the
# `configMap` part (the refusal lives in it) and the `workload` (to mount the
# token), and adds a ClusterRole and binding.
#
# Upgrades: the collector keeps no data. It reads its configuration at
# startup, and the events receiver starts watching from the current
# resourceVersion. 0.167.0 reads the package's configuration as 0.166.0
# does, so an upgrade needs no step unless `settings` uses something 0.167.0
# refuses. It refuses a receiver `tls` block that sets `ca_file` or `ca_pem`
# without `client_ca_file`, the legacy `include`/`exclude` match options of
# the `filter` processor (`spans`, `metrics.*`, `logs.*`),
# `add_metric_suffixes` on the `prometheus` exporter, and the feature gates
# `connector.routing.defaultErrorModeIgnore` and
# `exporter.prometheusexporter.DisableAddMetricSuffixes`. It enforces `auth`
# set on `extensions.health_check`, so the probes, which send no
# credentials, fail. It also logs a warning at startup that the `batch`
# processor is deprecated. Going back works the same way: deploy the older
# package. As in any rollout of an events instance, an Event that changes
# while the old and new pod both run may be written twice.

{
  scope,
  lib,
  kix,
  availability,
}:
let
  release = "0.167.0";
  name = scope.instanceName;

  grpcPort = 4317;
  httpPort = 4318;
  healthPort = 13133;
  metricsPort = 8888;
  exportedPort = 8889;

  configDir = "/etc/otelcol-contrib";
  configFile = "config.yaml";
in
{
  meta = {
    version = release;
    description = "OpenTelemetry Collector, a gateway Deployment or a node agent DaemonSet, receiving OTLP";
    owner = "platform";
  };

  deps.otlp.contract = kix.contracts.experimental.otlpEndpoint;
  deps.otlpLogs.contract = kix.contracts.loki;

  options = {
    image = kix.options.image {
      repository = "docker.io/otel/opentelemetry-collector-contrib";
      tag = release;
      digest = "sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0";
    };

    mode = lib.mkOption {
      type = lib.types.enum [
        "deployment"
        "daemonset"
      ];
      default = "deployment";
      description = "`deployment` runs a gateway whose replicas follow the availability level. `daemonset` runs an agent on every node, and the Service routes each pod's telemetry to the agent on its node (`internalTrafficPolicy: Local`).";
    };

    events.enabled = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Watch Kubernetes Events in every namespace and write each one to the collector's stdout as OTLP JSON, for a pod log shipper to collect. Needs `mode = \"deployment\"`, and runs the Deployment at one replica.";
    };

    kubernetesAttributes = {
      enabled = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Add the names of the sending pod, its namespace, its Deployment, StatefulSet, or DaemonSet, and its node to the traces, metrics, and logs in the package's pipelines. Grants the collector read access to pods in every namespace.";
      };
      ownNamespaceOnly = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "With `enabled`, add names only for pods in the collector's own namespace, and grant read access to pods in that namespace only.";
      };
    };

    prometheusExporter.enabled = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Serve the metrics the collector receives on port 8889 for Prometheus to scrape, with every resource attribute as a label. A `prometheus` dependency scrapes the port while `metrics.enabled` is true. In `deployment` mode this runs the Deployment at one replica.";
    };

    # The upstream chart sets no default. The memory limit is what
    # memory_limiter's percentages apply to.
    resources = kix.options.resources {
      requests = {
        cpu = "50m";
        memory = "128Mi";
      };
      limits = {
        cpu = "1";
        memory = "512Mi";
      };
    };

    env = kix.options.env // {
      description = "Extra environment variables for the collector, such as values that `settings` reads as `\${env:NAME}`: a string, a `fieldRef` source, or a `kix.untrackedRef` secretKeyRef.";
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "--feature-gates=+extension.healthcheck.useComponentStatus" ];
      description = "Flags appended after `--config`. `--config` and `--set` are refused: put configuration in `settings`.";
    };

    settings = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        exporters.debug.verbosity = "basic";
        service.pipelines.metrics = {
          receivers = [ "otlp" ];
          processors = [
            "memory_limiter"
            "batch"
          ];
          exporters = [ "debug" ];
        };
      };
      description = ''
        Collector configuration, deep-merged over the package's (see the
        package header); a list replaces the package's list. The package
        locks `extensions.health_check.endpoint` (the probes),
        `receivers.otlp.protocols.{grpc,http}.endpoint` (the Service),
        `service.telemetry.metrics.readers` (the metrics port),
        `exporters."otlp_grpc/traces".endpoint` (from `deps.otlp`),
        `exporters."otlp_http/logs".logs_endpoint` (from `deps.otlpLogs`),
        `exporters.prometheus.endpoint` (the Service),
        `processors.k8s_attributes.filter.namespace` (from
        `kubernetesAttributes.ownNamespaceOnly`),
        `processors.k8s_attributes.filter.node_from_env_var` (in `daemonset`
        mode), and `exporters."file/events".path`. The package locks a path
        only while it sets it. Setting a locked path fails evaluation.
        A `k8s_objects` receiver needs `events.enabled`, and each entry of
        its `objects` must watch core `events` (the RBAC grants nothing
        else). A `k8s_attributes` processor that signs in as the
        ServiceAccount needs `kubernetesAttributes.enabled`, and may extract
        only what the pods themselves say. `k8s_cluster`, `k8s_events`, and a
        `kubelet_stats` without a certificate or login of its own are refused:
        the package renders no RBAC for them. `health_check` is always in
        `service.extensions`.
      '';
    };

    metrics = kix.options.monitor;
  };

  assertions =
    { config, ... }:
    [
      {
        assertion = !(config.events.enabled && config.mode == "daemonset");
        message = "events.enabled needs mode = \"deployment\": every agent of a DaemonSet would watch the same Events and write each one once per node. Run events on a separate deployment-mode instance.";
      }
      {
        assertion = config.kubernetesAttributes.enabled || !config.kubernetesAttributes.ownNamespaceOnly;
        message = "kubernetesAttributes.ownNamespaceOnly = true has no effect while kubernetesAttributes.enabled is false. Set kubernetesAttributes.enabled = true, or remove ownNamespaceOnly.";
      }
    ];

  build = [
    (
      {
        self,
        config,
        scope,
        kix,
        otlp ? null,
        otlpLogs ? null,
        priorityClass ? null,
        prometheus ? null,
        ...
      }:
      let
        daemonset = config.mode == "daemonset";
        events = config.events.enabled;
        names = config.kubernetesAttributes.enabled;
        ownNamespaceOnly = config.kubernetesAttributes.ownNamespaceOnly;
        exported = config.prometheusExporter.enabled;
        # Only `metrics.enabled` changes the pod template; a prometheus
        # dependency adds the Service port and the ServiceMonitor.
        metricsOn = config.metrics.enabled;
        scraped = metricsOn && prometheus != null;

        tracesUrl = otlp.out.otlpGrpcUrl;
        # The gRPC exporter speaks TLS unless told otherwise, whatever the
        # URL's scheme.
        tracesTls = (otlp.out.tls or null) == true || lib.hasPrefix "https://" tracesUrl;

        # Loki takes OTLP logs under its base URL.
        logsUrl = "${lib.removeSuffix "/" (otlpLogs.out.pushUrl or otlpLogs.out.serviceUrl)}/otlp/v1/logs";

        # Why a Deployment runs one pod, or null when it may run more. The
        # ceiling below keeps the lib's spread and budgets at one.
        onePodReason =
          if events then
            "With `events.enabled = true`, every collector pod watches the same Kubernetes Events and would emit duplicates. Set `events.enabled = false` (or move `events.enabled = true` to a separate `otel-collector` instance) to run multiple gateway replicas."
          else if exported then
            "With `prometheusExporter.enabled = true`, a sender that reconnects to another collector pod would be counted twice until its old series expire. Set `prometheusExporter.enabled = false` (or move the metrics to a separate `otel-collector` instance) to run multiple gateway replicas."
          else
            null;

        replicas =
          if onePodReason != null then
            1
          else
            kix.availability.pick availability {
              none = 1;
              pod = 2;
              node = 2;
              zone = 2;
            };

        builtinSettings = {
          extensions.health_check.endpoint = "0.0.0.0:${toString healthPort}";

          receivers = {
            otlp.protocols = {
              grpc.endpoint = "0.0.0.0:${toString grpcPort}";
              http.endpoint = "0.0.0.0:${toString httpPort}";
            };
          }
          // lib.optionalAttrs events {
            # Watch from the current resourceVersion: only Events created or
            # changed after the collector starts. DELETED arrives for every
            # Event when its TTL (the API server's --event-ttl) expires.
            k8s_objects.objects = [
              {
                name = "events";
                mode = "watch";
                exclude_watch_type = [ "DELETED" ];
              }
            ];
          };

          processors = {
            # Percentages of the cgroup memory limit, as upstream advises in
            # containers.
            memory_limiter = {
              check_interval = "1s";
              limit_percentage = 80;
              spike_limit_percentage = 25;
            };
            batch = { };
          }
          // lib.optionalAttrs names {
            k8s_attributes = {
              # Without this the first data after a start has no names.
              wait_for_metadata = true;
              filter =
                lib.optionalAttrs ownNamespaceOnly { namespace = scope.namespaceName; }
                // lib.optionalAttrs daemonset { node_from_env_var = "K8S_NODE_NAME"; };
              extract.metadata = [
                "k8s.pod.ip"
                "k8s.namespace.name"
                "k8s.pod.name"
                "k8s.pod.uid"
                "k8s.deployment.name"
                "k8s.statefulset.name"
                "k8s.daemonset.name"
                "k8s.node.name"
              ];
            };
          };

          exporters =
            lib.optionalAttrs (otlp != null) {
              # The URL travels through the ConfigMap into the pod, which
              # gives the dependency edge and the derived egress.
              "otlp_grpc/traces" = {
                endpoint = tracesUrl;
                tls.insecure = !tracesTls;
              };
            }
            // lib.optionalAttrs (otlpLogs != null) {
              "otlp_http/logs".logs_endpoint = logsUrl;
            }
            // lib.optionalAttrs exported {
              prometheus = {
                endpoint = "0.0.0.0:${toString exportedPort}";
                resource_constant_labels.included = [ "*" ];
              };
            }
            // lib.optionalAttrs events {
              # One OTLP JSON object per line. stdout is the collector's
              # own, so the pod log shipper reads it; the collector's logs
              # go to stderr.
              "file/events" = {
                path = "/dev/stdout";
                append = true;
                format = "json";
              };
            };

          service = {
            extensions = [ "health_check" ];
            telemetry.metrics =
              if metricsOn then
                {
                  readers = [
                    {
                      pull.exporter.prometheus = {
                        host = "0.0.0.0";
                        port = metricsPort;
                      };
                    }
                  ];
                }
              else
                { level = "none"; };
            pipelines =
              let
                fromOtlp = exporter: {
                  receivers = [ "otlp" ];
                  processors = [ "memory_limiter" ] ++ lib.optional names "k8s_attributes" ++ [ "batch" ];
                  exporters = [ exporter ];
                };
              in
              lib.optionalAttrs (otlp != null) { traces = fromOtlp "otlp_grpc/traces"; }
              // lib.optionalAttrs (otlpLogs != null) { logs = fromOtlp "otlp_http/logs"; }
              // lib.optionalAttrs exported { metrics = fromOtlp "prometheus"; }
              // lib.optionalAttrs events {
                # No batch processor, so each line holds one event.
                "logs/events" = {
                  receivers = [ "k8s_objects" ];
                  processors = [ "memory_limiter" ];
                  exporters = [ "file/events" ];
                };
              };
          };
        };

        merged = kix.mergeGuarded {
          inherit scope;
          option = "settings";
          locked = [
            "extensions.health_check.endpoint"
            "receivers.otlp.protocols.grpc.endpoint"
            "receivers.otlp.protocols.http.endpoint"
            "service.telemetry.metrics.readers"
          ]
          ++ lib.optional (otlp != null) [
            "exporters"
            "otlp_grpc/traces"
            "endpoint"
          ]
          ++ lib.optional events [
            "exporters"
            "file/events"
            "path"
          ]
          ++ lib.optional (names && ownNamespaceOnly) "processors.k8s_attributes.filter.namespace"
          ++ lib.optional (names && daemonset) "processors.k8s_attributes.filter.node_from_env_var"
          ++ lib.optional exported "exporters.prometheus.endpoint"
          ++ lib.optional (otlpLogs != null) [
            "exporters"
            "otlp_http/logs"
            "logs_endpoint"
          ];
        } builtinSettings config.settings;

        # A component's type is its key up to the first `/`. The collector
        # also accepts a component under its older type names.
        ofType =
          types: section:
          let
            components = merged.${section} or { };
          in
          if builtins.isAttrs components then
            builtins.filter (key: builtins.elem (builtins.head (lib.splitString "/" key)) types) (
              builtins.attrNames components
            )
          else
            [ ];

        # Receivers that read the cluster, or the kubelet as the collector's
        # ServiceAccount. The package renders no RBAC for them.
        # `kubelet_stats` signs in with a certificate unless told otherwise.
        kubeletAsAccount =
          key:
          let
            receiver = merged.receivers.${key};
            auth = receiver.auth_type or "tls";
          in
          auth == "serviceAccount" || (auth == "tls" && !(receiver ? cert_file));
        unsupported =
          ofType [ "k8s_cluster" "k8s_events" ] "receivers"
          ++ builtins.filter kubeletAsAccount (ofType [ "kubelet_stats" "kubeletstats" ] "receivers");

        # With `passthrough` the processor does not ask the API server, and
        # any other `auth_type` brings a login of its own.
        attributesProcessors = builtins.filter (
          key:
          let
            processor = merged.processors.${key};
          in
          !(processor.passthrough or false) && (processor.auth_type or "serviceAccount") == "serviceAccount"
        ) (ofType [ "k8s_attributes" "k8sattributes" ] "processors");

        # The settings that make a processor read more than the pods the
        # package lets it read.
        beyondPods =
          key:
          let
            processor = merged.processors.${key};
            extract = processor.extract or { };
            fromOthers =
              field:
              map (e: "extract.${field} from ${e.from}") (
                builtins.filter (
                  e:
                  !(builtins.elem (e.from or "pod") [
                    ""
                    "pod"
                  ])
                ) (extract.${field} or [ ])
              );
          in
          map (m: "extract.metadata ${m}") (
            lib.intersectLists [
              "k8s.cluster.uid"
              "k8s.cronjob.uid"
              "k8s.deployment.uid"
              "k8s.node.uid"
            ] (extract.metadata or [ ])
          )
          ++ fromOthers "labels"
          ++ fromOthers "annotations"
          ++ lib.optional (processor.kubelet.enabled or false) "kubelet.enabled";
        tooWide = builtins.filter (key: beyondPods key != [ ]) attributesProcessors;
        otherNamespaces = builtins.filter (
          key: ownNamespaceOnly && (merged.processors.${key}.filter.namespace or null) != scope.namespaceName
        ) attributesProcessors;

        # The collector takes `headers` as a map or as a list of name and value.
        logHeaders =
          let
            headers = merged.exporters."otlp_http/logs".headers or { };
          in
          if builtins.isList headers then headers else lib.mapAttrsToList lib.nameValuePair headers;
        tenantMissing =
          otlpLogs != null
          && kix.contracts.loki.helpers.tenantsEnabled otlpLogs == true
          && !(builtins.any (
            header: lib.toLower (header.name or "") == "x-scope-orgid" && (header.value or "") != ""
          ) logHeaders);

        # The ClusterRole grants core/v1 events only, so every object a
        # k8s_objects receiver lists must be that resource.
        watchesEvents = o: builtins.isAttrs o && (o.name or null) == "events" && (o.group or "") == "";
        objectsReceivers = ofType [
          "k8s_objects"
          "k8sobjects"
        ] "receivers";
        badObjects = builtins.filter (
          key:
          let
            objects = merged.receivers.${key}.objects or null;
          in
          !(builtins.isList objects && objects != [ ] && builtins.all watchesEvents objects)
        ) objectsReceivers;

        refusals =
          lib.optional (unsupported != [ ])
            "settings sets receivers.${lib.concatStringsSep ", receivers." unsupported}, which needs a ServiceAccount token and RBAC this package does not render. Remove it, or replace the configMap and workload parts and add a ClusterRole through partsOverlays."
          ++
            lib.optional (attributesProcessors != [ ] && !names)
              "settings sets processors.${builtins.head attributesProcessors}, but kubernetesAttributes.enabled is false, so the collector may not read pods. Set kubernetesAttributes.enabled = true."
          ++
            lib.optional (names && tooWide != [ ])
              "settings.processors.${builtins.head tooWide} sets ${lib.concatStringsSep ", " (beyondPods (builtins.head tooWide))}, which reads more than pods, and the collector may read only pods. Remove that setting."
          ++
            lib.optional (names && otherNamespaces != [ ])
              "settings.processors.\"${builtins.head otherNamespaces}\" would read the pods of every namespace, and with kubernetesAttributes.ownNamespaceOnly the collector may read only those of its own. Set settings.processors.\"${builtins.head otherNamespaces}\".filter.namespace = \"${scope.namespaceName}\"."
          ++ lib.optional tenantMissing "deps.otlpLogs requires a tenant ID on every log push (out.tenants.enabled = true). Set settings.exporters.\"otlp_http/logs\".headers.\"X-Scope-OrgID\" to a Loki tenant ID."
          ++
            lib.optional (objectsReceivers != [ ] && !events)
              "settings sets receivers.${builtins.head objectsReceivers}, which needs events.enabled = true (the ServiceAccount token and the events RBAC)."
          ++
            lib.optional (events && badObjects != [ ])
              "receivers.${builtins.head badObjects}.objects must be a non-empty list whose entries all have name = \"events\" and no group other than \"\" (core/v1 Events), the only resource the package's ClusterRole grants.";

        # The configMap part throws, so a partsOverlays entry that replaces
        # it also clears the refusal.
        checkedConfig =
          if refusals == [ ] then
            collectorConfig
          else
            scope.fail {
              id = "K6080";
              message = "${lib.concatStringsSep " " refusals}";
            };

        # The collector opens the otlp receiver only when a pipeline lists it.
        otlpServed = builtins.any (p: builtins.elem "otlp" (p.receivers or [ ])) (
          builtins.attrValues pipelines
        );
        notServed = scope.fail {
          message = "no pipeline lists the otlp receiver, so nothing answers on its OTLP addresses.";
          fix = "Add a pipeline that receives from otlp (deps.otlp adds one), or send to another endpoint.";
        };

        userExtensions = merged.service.extensions or [ ];
        collectorConfig =
          if builtins.isList userExtensions then
            lib.recursiveUpdate merged {
              service.extensions = lib.unique ([ "health_check" ] ++ userExtensions);
            }
          else
            scope.fail {
              option = "settings.service.extensions";
              message = "settings.service.extensions must be a list of extension names; got ${builtins.typeOf userExtensions}.";
            };

        pipelines = collectorConfig.service.pipelines or { };

        probe = {
          httpGet = {
            path = "/";
            port = "health";
          };
          periodSeconds = 10;
        };

        podSpec = {
          serviceAccount = self.serviceAccount;
          # Kubernetes' default. The batch processor's default timeout is
          # 200ms, so its batch in hand is sent well within it.
          terminationGracePeriodSeconds = 30;
          securityContext = {
            runAsNonRoot = true;
            # The image's otel user.
            runAsUser = 10001;
            runAsGroup = 10001;
            seccompProfile.type = "RuntimeDefault";
          };
          containers = [
            {
              name = "otel-collector";
              image = kix.image.ref config.image;
              imagePullPolicy = config.image.pullPolicy;
              # The collector parses flags with cobra and pflag
              # (otelcol/command.go upstream).
              args = kix.mergeArgs {
                inherit scope;
                parser = "gnu";
                args = [
                  {
                    flags = [ "--config=${configDir}/${configFile}" ];
                    from = "the settings option";
                    fix = "Remove it from extraArgs and configure the collector in settings instead.";
                  }
                  {
                    names = [ "--set" ];
                    reason = "--set overrides configuration fields at startup, bypassing this package's checks on settings.";
                    fix = "Remove --set from extraArgs and configure the collector in settings instead.";
                  }
                ];
              } config.extraArgs;
              env = kix.mkEnvVars (
                kix.mergeEnv {
                  inherit scope;
                  owned = lib.optional (names && daemonset) {
                    vars.K8S_NODE_NAME.valueFrom.fieldRef.fieldPath = "spec.nodeName";
                    from = "kubernetesAttributes.enabled";
                    fix = "Remove it from env: the agent reads the pods of the node this variable names.";
                  };
                } config.env
              );
              ports = [
                (kix.port "otlp-grpc" grpcPort)
                (kix.port "otlp-http" httpPort)
                (kix.port "health" healthPort)
              ]
              ++ lib.optional metricsOn (kix.port "metrics" metricsPort)
              ++ lib.optional exported (kix.port "prometheus" exportedPort);
              livenessProbe = probe;
              readinessProbe = probe;
              resources = config.resources;
              securityContext = {
                allowPrivilegeEscalation = false;
                readOnlyRootFilesystem = true;
                capabilities.drop = [ "ALL" ];
              };
            }
          ];
        }
        // lib.optionalAttrs (priorityClass != null) {
          priorityClassName = priorityClass.out.name;
        }
        // lib.optionalAttrs (!events && !names) {
          # Nothing else calls the API server.
          automountServiceAccountToken = false;
        }
        // lib.optionalAttrs daemonset {
          # Every node a workload may send from, the control plane included.
          tolerations = [
            {
              operator = "Exists";
              effect = "NoSchedule";
            }
          ];
          nodeSelector."kubernetes.io/os" = "linux";
        };

        workloadBody = {
          inherit name;
          spec = {
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.annotations."checksum/config" = self.configMap.out.contentHash;
              spec = podSpec;
            };
          }
          // lib.optionalAttrs (!daemonset) { inherit replicas; };
        };

        inherit (scope.rbac)
          core
          grant
          watch
          mkClusterRoleSet
          mkRoleSet
          ;
      in
      if !builtins.isAttrs pipelines then
        scope.fail {
          option = "settings.service.pipelines";
          message = "settings.service.pipelines must be an attribute set of pipelines; got ${builtins.typeOf pipelines}.";
        }
      else if pipelines == { } then
        scope.fail {
          message = "the collector has no pipeline and would refuse to start.";
          fix = "Wire an OTLP endpoint with deps.otlp, set events.enabled, or define service.pipelines in settings.";
        }
      else
        {
          configMap = scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "${name}-config";
            data.${configFile} = builtins.toJSON checkedConfig;
          };

          configMount = kix.mount.configMap self.configMap {
            mountPath = configDir;
            readOnly = true;
          };

          serviceAccount = scope.mkResource {
            apiVersion = "v1";
            kind = "ServiceAccount";
            inherit name;
          };

          workload =
            workloadBody
            |> kix.withMounts [ self.configMount ]
            |> (
              if daemonset then
                scope.mkDaemonSet
              else
                (
                  w:
                  scope.mkDeployment (
                    w
                    // lib.optionalAttrs (onePodReason != null) {
                      availability = {
                        max = "none";
                        reason = onePodReason;
                      };
                    }
                  )
                )
            );

          service =
            self.workload
            |> kix.service.fromWorkload (
              {
                inherit name;
                ports = [
                  {
                    name = "otlp-grpc";
                    port = grpcPort;
                    targetPort = "otlp-grpc";
                    appProtocol = "grpc";
                  }
                  {
                    name = "otlp-http";
                    port = httpPort;
                    targetPort = "otlp-http";
                  }
                ]
                ++ lib.optional scraped {
                  name = "metrics";
                  port = metricsPort;
                  targetPort = "metrics";
                }
                ++ lib.optional exported {
                  name = "prometheus";
                  port = exportedPort;
                  targetPort = "prometheus";
                };
              }
              // lib.optionalAttrs daemonset { spec.internalTrafficPolicy = "Local"; }
            )
            |> scope.mkResource;

          root = {
            resource = self.service;
            # Without the receiver the addresses throw when a consumer reads
            # them; `check` would force them here.
            out =
              if otlpServed then
                kix.contracts.experimental.otlpEndpoint.check scope {
                  otlpGrpcUrl = self.service.out.url { port = grpcPort; };
                  otlpHttpUrl = self.service.out.url { port = httpPort; };
                  tls = false;
                }
                // {
                  version = kix.image.version config.image;
                }
              else
                {
                  otlpGrpcUrl = notServed;
                  otlpHttpUrl = notServed;
                  tls = false;
                  version = kix.image.version config.image;
                };
          };
        }
        # The role name joins the namespace and the instance with a dot,
        # which neither contains, so two instances never share it.
        // lib.optionalAttrs (events || (names && !ownNamespaceOnly)) (
          mkClusterRoleSet scope {
            subjects = [ self.serviceAccount ];
            labels = scope.selectorLabels;
            roles.${"${scope.namespaceName}.${name}"} = grant (
              lib.optional events (core.events |> watch)
              ++ lib.optional (names && !ownNamespaceOnly) (core.pods |> watch)
            );
          }
        )
        // lib.optionalAttrs (names && ownNamespaceOnly) (
          mkRoleSet scope {
            subjects = [ self.serviceAccount ];
            labels = scope.selectorLabels;
            roles."${name}-pods" = grant [ (core.pods |> watch) ];
          }
        )
    )

    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      kix.monitor {
        service = "service";
        extraEndpoints = lib.optional config.prometheusExporter.enabled { port = "prometheus"; };
        alerts =
          let
            scoped = ''namespace="${scope.namespaceName}", service="${name}"'';
          in
          {
            OtelCollectorDown = {
              expr = kix.targetDownExpr { selector = scoped; };
              "for" = "10m";
              severity = "critical";
              summary = "An OpenTelemetry Collector is down.";
              description = "Prometheus has scraped no collector of {{ $labels.namespace }}/{{ $labels.service }} for 10 minutes; telemetry sent to it is lost. Check the instance's pods.";
            };
          };
      } args
    )
  ];
}
