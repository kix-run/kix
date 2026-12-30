# Tests for kix/packages/experimental/otel-collector: the pipelines each dependency and
# toggle adds, the refusal of a configuration without a pipeline, events in
# daemonset mode, the events receiver's objects, the locked settings paths,
# the refused Kubernetes components, and owned flags, the Kubernetes names and
# the pods they read, the logs and metrics pipelines, the OTLP addresses in
# `out`, the daemonset Service, replicas under events, the metrics toggle,
# and the priority class. The collector runs in namespace `otel` with an
# OTLP endpoint stub answering `otlp`.

{
  lib,
  eval,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  prometheusStub,
  alertRulesOf,
  allSelect,
  ...
}:

let
  otelPackage = import ../../../packages/experimental/otel-collector;

  # An OTLP endpoint provider in the contract's shape. `tls` is published
  # only when it is not "absent".
  tracesPackage =
    tls:
    { ... }:
    {
      meta = {
        version = "test";
        description = "OTLP endpoint stub";
        owner = "test";
        defaultAliases = [ "otlp" ];
      };
      build =
        { self, scope, ... }:
        {
          marker = scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "backend";
          };
          root = {
            resource = self.marker;
            out = {
              otlpGrpcUrl = "http://backend.otel.svc:4317";
              otlpHttpUrl = "http://backend.otel.svc:4318";
            }
            // lib.optionalAttrs (tls != "absent") { inherit tls; };
          };
        };
    };

  clusterWith =
    {
      config ? { },
      traces ? null,
      prometheus ? false,
      availability ? null,
    }:
    mkCluster [
      {
        instances.otel = {
          collector = {
            package = otelPackage;
            inherit config;
          }
          // lib.optionalAttrs (availability != null) { inherit availability; };
        }
        // lib.optionalAttrs (traces != null) {
          backend.package = tracesPackage traces;
        };
      }
      (lib.optionalAttrs prometheus {
        instances.monitoring.prometheus.package = prometheusStub;
      })
      (lib.optionalAttrs (availability != null) {
        cluster.capabilities.multiNode = true;
      })
    ];

  events.config.events.enabled = true;

  # A collector that sends its logs to a Loki that publishes `out`.
  withLoki =
    out: settings:
    mkCluster [
      (
        { ref, ... }:
        {
          instances.otel = {
            loki.package = eval.mkImport { inherit out; };
            collector = {
              package = otelPackage;
              config = { inherit settings; };
              deps.otlpLogs = ref.otel.loki;
            };
          };
        }
      )
    ];

  configOf =
    cluster:
    builtins.fromJSON
      (byName "collector-config" (ofKind "ConfigMap" (manifests cluster))).data."config.yaml";
  workloadOf = kind: cluster: byName "collector" (ofKind kind (manifests cluster));
  containerOf =
    cluster: builtins.head (workloadOf "Deployment" cluster).spec.template.spec.containers;
  serviceOf = cluster: byName "collector" (ofKind "Service" (manifests cluster));
  servicePortsOf = cluster: map (p: p.name) (serviceOf cluster).spec.ports;

  # The package's own assertions, called directly to read their messages.
  assertionMessages =
    config:
    map (a: a.message) (
      builtins.filter (a: !a.assertion) (
        (otelPackage {
          scope = {
            instanceName = "collector";
            namespaceName = "otel";
          };
          inherit lib;
          kix = { };
          availability = "none";
        }).assertions
          {
            config = {
              kubernetesAttributes = {
                enabled = false;
                ownNamespaceOnly = false;
              };
            }
            // config;
          }
      )
    );
in
{
  # With events on, the Deployment runs one pod, the ClusterRole grants
  # events only, and the logs/events pipeline writes to stdout. This is the
  # positive control for the refusals below.
  otel-collector-events =
    let
      c = clusterWith events;
      cfg = configOf c;
      role = byName "otel.collector" (ofKind "ClusterRole" (manifests c));
    in
    (
      (workloadOf "Deployment" c).spec.replicas == 1
      && cfg.service.pipelines."logs/events".receivers == [ "k8s_objects" ]
      && cfg.exporters."file/events".path == "/dev/stdout"
      &&
        cfg.receivers.k8s_objects.objects == [
          {
            name = "events";
            mode = "watch";
            exclude_watch_type = [ "DELETED" ];
          }
        ]
      && map (r: r.resources) role.rules == [ [ "events" ] ]
      && !((workloadOf "Deployment" c).spec.template.spec ? automountServiceAccountToken)
    )
    || throw "otel-collector events: config ${builtins.toJSON cfg}";

  # Without a dependency, events, or a pipeline in settings, the collector
  # would refuse to start.
  otel-collector-no-pipeline-refused =
    evalFails (clusterWith { })
    && !(evalFails (clusterWith {
      config.settings = {
        exporters.debug = { };
        service.pipelines.traces = {
          receivers = [ "otlp" ];
          exporters = [ "debug" ];
        };
      };
    }));

  # Events in daemonset mode are refused with a message naming the mode.
  otel-collector-events-daemonset-refused =
    let
      messages = assertionMessages {
        mode = "daemonset";
        events.enabled = true;
      };
    in
    (
      evalFails (clusterWith {
        config = {
          mode = "daemonset";
          events.enabled = true;
        };
      })
      && builtins.length messages == 1
      && lib.hasInfix "mode = \"deployment\"" (builtins.head messages)
      &&
        assertionMessages {
          mode = "deployment";
          events.enabled = true;
        } == [ ]
    )
    || throw "otel-collector events in daemonset mode: ${builtins.toJSON messages}";

  # The otlp dependency adds the exporter and the traces pipeline. A
  # plaintext endpoint sets tls.insecure; out.tls = true leaves TLS on.
  otel-collector-traces =
    let
      plain = configOf (clusterWith {
        traces = false;
      });
      absent = configOf (clusterWith {
        traces = "absent";
      });
      secure = configOf (clusterWith {
        traces = true;
      });
    in
    (
      plain.exporters."otlp_grpc/traces".endpoint == "http://backend.otel.svc:4317"
      && plain.exporters."otlp_grpc/traces".tls.insecure
      && absent.exporters."otlp_grpc/traces".tls.insecure
      && !secure.exporters."otlp_grpc/traces".tls.insecure
      &&
        plain.service.pipelines.traces == {
          receivers = [ "otlp" ];
          processors = [
            "memory_limiter"
            "batch"
          ];
          exporters = [ "otlp_grpc/traces" ];
        }
      && !(plain.service.pipelines ? "logs/events")
    )
    || throw "otel-collector traces: ${builtins.toJSON plain}";

  # out publishes the Service's OTLP addresses while a pipeline lists the
  # otlp receiver. With only events, reading them fails, and so does an
  # agent that forwards to that instance; the same agent forwarding to a
  # gateway with a traces pipeline evaluates.
  otel-collector-out =
    let
      out = (clusterWith (events // { traces = false; })).instances.otel.collector.out;
      eventsOnly = (clusterWith events).instances.otel.collector.out;
      # The gateway binds the backend through the otlp alias when one is
      # present; the agent names the gateway.
      withAgent =
        backend:
        mkCluster [
          (
            { ref, ... }:
            {
              instances.otel = {
                gateway = {
                  package = otelPackage;
                  config = events.config;
                };
                agent = {
                  package = otelPackage;
                  config.mode = "daemonset";
                  deps.otlp = ref.otel.gateway;
                };
              }
              // lib.optionalAttrs backend { backend.package = tracesPackage false; };
            }
          )
        ];
    in
    (
      lib.hasPrefix "http://collector.otel.svc." out.otlpGrpcUrl
      && lib.hasSuffix ":4317" out.otlpGrpcUrl
      && lib.hasSuffix ":4318" out.otlpHttpUrl
      && out.tls == false
      && !(builtins.tryEval eventsOnly.otlpGrpcUrl).success
      && !(builtins.tryEval eventsOnly.otlpHttpUrl).success
      && eventsOnly.tls == false
      && !(evalFails (withAgent true))
      && evalFails (withAgent false)
    )
    || throw "otel-collector out: ${builtins.toJSON out}";

  # Each locked settings path is refused; other keys merge, and
  # health_check stays in service.extensions when settings replaces the
  # list. receivers.k8s_objects needs events.enabled.
  otel-collector-locked-settings =
    let
      withSettings =
        settings:
        clusterWith {
          traces = false;
          config = events.config // {
            kubernetesAttributes.enabled = true;
            prometheusExporter.enabled = true;
            inherit settings;
          };
        };
      accepted = builtins.filter (s: !(evalFails (withSettings s))) [
        { extensions.health_check.endpoint = "0.0.0.0:1"; }
        { receivers.otlp.protocols.grpc.endpoint = "0.0.0.0:1"; }
        { receivers.otlp.protocols.http.endpoint = "0.0.0.0:1"; }
        { service.telemetry.metrics.readers = [ ]; }
        { exporters."otlp_grpc/traces".endpoint = "elsewhere:4317"; }
        { exporters."file/events".path = "/tmp/events"; }
        { exporters.prometheus.endpoint = "0.0.0.0:1"; }
        { exporters = null; }
      ];
      merged = configOf (withSettings {
        processors.batch.timeout = "5s";
        extensions.pprof = { };
        service.extensions = [ "pprof" ];
      });
    in
    (
      accepted == [ ]
      && merged.processors.batch.timeout == "5s"
      &&
        merged.service.extensions == [
          "health_check"
          "pprof"
        ]
      && evalFails (clusterWith {
        traces = false;
        config.settings.receivers.k8s_objects.auth_type = "serviceAccount";
      })
    )
    || throw "otel-collector settings accepted locked paths: ${builtins.toJSON accepted}";

  # The pods get the class of deps.priorityClass.
  otel-collector-priority-class =
    let
      classOf =
        mode:
        let
          cluster = mkCluster [
            (
              { ref, ... }:
              {
                instances.otel = {
                  backend.package = tracesPackage false;
                  collector = {
                    package = otelPackage;
                    config = { inherit mode; };
                    deps.priorityClass = ref.otel.telemetry-first;
                  };
                  telemetry-first = {
                    package = import ../../../packages/stable/priority-class;
                    config.value = 1000;
                  };
                };
              }
            )
          ];
          kind = if mode == "daemonset" then "DaemonSet" else "Deployment";
        in
        (byName "collector" (ofKind kind (manifests cluster))).spec.template.spec.priorityClassName;
    in
    classOf "deployment" == "telemetry-first" && classOf "daemonset" == "telemetry-first";

  # The package locks the paths of an optional part only while that part is
  # on, so an instance may bring its own exporters and narrow the pods.
  otel-collector-locks-follow-the-options =
    let
      withSettings =
        config: settings:
        evalFails (clusterWith {
          traces = false;
          config = config // {
            inherit settings;
          };
        });
      exporter.exporters.prometheus.endpoint = "0.0.0.0:9090";
      names.kubernetesAttributes.enabled = true;
      ownNamespace.kubernetesAttributes = {
        enabled = true;
        ownNamespaceOnly = true;
      };
      agent = names // {
        mode = "daemonset";
      };
      namespace.processors.k8s_attributes.filter.namespace = "apps";
      node.processors.k8s_attributes.filter.node_from_env_var = "MY_NODE";
      logs.exporters."otlp_http/logs".logs_endpoint = "http://elsewhere:3100/otlp/v1/logs";
    in
    withSettings { prometheusExporter.enabled = true; } exporter
    && !(withSettings { } exporter)
    && withSettings ownNamespace namespace
    && !(withSettings names namespace)
    && withSettings agent node
    && !(withSettings names node)
    && evalFails (withLoki { serviceUrl = "http://loki.logs.svc:3100"; } logs)
    && !(withSettings { } logs)
    && !(evalFails (clusterWith {
      config.settings = {
        exporters."otlp_grpc/traces".endpoint = "backend:4317";
        service.pipelines.traces = {
          receivers = [ "otlp" ];
          exporters = [ "otlp_grpc/traces" ];
        };
      };
    }));

  # settings may replace the events receiver's objects to narrow the watch,
  # as long as every entry is core/v1 events; any other resource, group, or
  # an empty list is refused, as is a second k8s_objects receiver without
  # events.enabled.
  otel-collector-events-objects =
    let
      withObjects =
        objects:
        clusterWith {
          config = events.config // {
            settings.receivers.k8s_objects = { inherit objects; };
          };
        };
      narrowed = [
        {
          name = "events";
          mode = "watch";
          field_selector = "type=Warning";
          namespaces = [ "apps" ];
        }
      ];
    in
    (
      (configOf (withObjects narrowed)).receivers.k8s_objects.objects == narrowed
      && evalFails (withObjects [ { name = "pods"; } ])
      && evalFails (withObjects [
        {
          name = "events";
          group = "events.k8s.io";
        }
      ])
      && evalFails (withObjects [ ])
      && evalFails (clusterWith {
        traces = false;
        config.settings.receivers."k8s_objects/pods".objects = [ { name = "events"; } ];
      })
      && evalFails (clusterWith {
        traces = false;
        config.settings.receivers.k8sobjects.objects = [ { name = "events"; } ];
      })
    )
    || throw "otel-collector events objects: ${builtins.toJSON (configOf (withObjects narrowed)).receivers}";

  # Components that need a token and RBAC the package does not render are
  # refused, under any key suffix and with events on. A partsOverlays entry
  # that replaces the configMap part clears the refusal, as the message says.
  otel-collector-k8s-components-refused =
    let
      withSettings =
        settings:
        clusterWith {
          traces = false;
          config = { inherit settings; };
        };
      accepted = builtins.filter (s: !(evalFails (withSettings s))) [
        { processors.k8s_attributes = { }; }
        { processors."k8s_attributes/pods" = { }; }
        { processors.k8sattributes = { }; }
        { processors."k8sattributes/pods" = { }; }
        { receivers.k8s_cluster = { }; }
        { receivers.k8s_events = { }; }
        { receivers.kubelet_stats = { }; }
        { receivers.kubeletstats = { }; }
        { receivers.kubelet_stats.auth_type = "serviceAccount"; }
      ];
      overlaid = mkCluster [
        {
          instances.otel = {
            backend.package = tracesPackage false;
            collector = {
              package = otelPackage;
              config.settings.processors.k8sattributes = { };
              partsOverlays = [
                (scope: _self: _base: {
                  configMap = scope.mkResource {
                    apiVersion = "v1";
                    kind = "ConfigMap";
                    name = "collector-config";
                    data."config.yaml" = "{}";
                  };
                })
              ];
            };
          };
        }
      ];
    in
    (
      accepted == [ ]
      && evalFails (clusterWith {
        traces = false;
        config = events.config // {
          settings.processors.k8sattributes = { };
        };
      })
      && !(evalFails overlaid)
      # These two never use the ServiceAccount.
      && !(evalFails (withSettings {
        processors.k8s_attributes.passthrough = true;
        receivers.kubelet_stats.auth_type = "none";
      }))
      && !(evalFails (withSettings {
        processors.k8s_attributes.auth_type = "kubeConfig";
        receivers.kubelet_stats = {
          cert_file = "/certs/tls.crt";
          key_file = "/certs/tls.key";
        };
      }))
    )
    || throw "otel-collector k8s components accepted: ${builtins.toJSON accepted}";

  # kubernetesAttributes puts the processor before batch in every pipeline
  # that receives OTLP, mounts the token, and grants read access to pods and
  # nothing else.
  otel-collector-kubernetes-names =
    let
      c = clusterWith {
        traces = false;
        config = events.config // {
          kubernetesAttributes.enabled = true;
          prometheusExporter.enabled = true;
        };
      };
      plain = clusterWith {
        traces = false;
        config.kubernetesAttributes.enabled = true;
      };
      cfg = configOf c;
      named = [
        "memory_limiter"
        "k8s_attributes"
        "batch"
      ];
    in
    (
      cfg.service.pipelines.traces.processors == named
      && cfg.service.pipelines.metrics.processors == named
      && cfg.service.pipelines."logs/events".processors == [ "memory_limiter" ]
      && cfg.processors.k8s_attributes.wait_for_metadata
      && builtins.elem "k8s.pod.ip" cfg.processors.k8s_attributes.extract.metadata
      && !(cfg.processors.k8s_attributes ? pod_association)
      && cfg.processors.k8s_attributes.filter == { }
      &&
        (byName "otel.collector" (ofKind "ClusterRole" (manifests plain))).rules == [
          {
            apiGroups = [ "" ];
            resources = [ "pods" ];
            verbs = [
              "get"
              "list"
              "watch"
            ];
          }
        ]
      &&
        lib.concatMap (r: r.resources) (byName "otel.collector" (ofKind "ClusterRole" (manifests c))).rules
        == [
          "events"
          "pods"
        ]
      && !((workloadOf "Deployment" plain).spec.template.spec ? automountServiceAccountToken)
    )
    || throw "otel-collector kubernetes names: ${builtins.toJSON cfg}";

  # ownNamespaceOnly grants a Role in the instance's namespace and no
  # ClusterRole, and an agent watches the pods of its own node.
  otel-collector-kubernetes-names-narrowed =
    let
      c = clusterWith {
        traces = false;
        config = {
          mode = "daemonset";
          kubernetesAttributes = {
            enabled = true;
            ownNamespaceOnly = true;
          };
        };
      };
      role = byName "collector-pods" (ofKind "Role" (manifests c));
      env = (builtins.head (workloadOf "DaemonSet" c).spec.template.spec.containers).env;
    in
    (
      role.metadata.namespace == "otel"
      && map (r: r.resources) role.rules == [ [ "pods" ] ]
      && byName "otel.collector" (ofKind "ClusterRole" (manifests c)) == null
      &&
        (configOf c).processors.k8s_attributes.filter == {
          namespace = "otel";
          node_from_env_var = "K8S_NODE_NAME";
        }
      &&
        env == [
          {
            name = "K8S_NODE_NAME";
            valueFrom.fieldRef.fieldPath = "spec.nodeName";
          }
        ]
      # Without enabled the option would do nothing.
      && evalFails (clusterWith {
        traces = false;
        config.kubernetesAttributes.ownNamespaceOnly = true;
      })
    )
    || throw "otel-collector own namespace: ${builtins.toJSON (configOf c).processors}";

  # Settings may extract what a pod says about itself. What needs another
  # resource, or the kubelet, is refused under either name of the processor.
  # With ownNamespaceOnly a second processor must keep to that namespace.
  otel-collector-kubernetes-names-beyond-pods-refused =
    let
      withProcessor =
        ownNamespaceOnly: key: processor:
        evalFails (clusterWith {
          traces = false;
          config = {
            kubernetesAttributes = {
              enabled = true;
              inherit ownNamespaceOnly;
            };
            settings.processors.${key} = processor;
          };
        });
      labels = from: [
        (
          {
            tag_name = "team";
            key = "team";
          }
          // from
        )
      ];
      beyond =
        map (uid: { extract.metadata = [ uid ]; }) [
          "k8s.cluster.uid"
          "k8s.cronjob.uid"
          "k8s.deployment.uid"
          "k8s.node.uid"
        ]
        ++ [
          { extract.labels = labels { from = "namespace"; }; }
          { extract.annotations = labels { from = "deployment"; }; }
          { kubelet.enabled = true; }
        ];
      within = {
        extract.labels = labels { };
        extract.annotations = labels { from = "pod"; };
      };
    in
    builtins.all
      (key: builtins.all (withProcessor false key) beyond && !(withProcessor false key within))
      [
        "k8s_attributes"
        "k8sattributes"
        "k8s_attributes/more"
      ]
    && !(withProcessor true "k8s_attributes" within)
    && withProcessor true "k8s_attributes/more" within
    && !(withProcessor true "k8s_attributes/more" (within // { filter.namespace = "otel"; }));

  # deps.otlpLogs sends logs to Loki's OTLP endpoint. A Loki that requires a
  # tenant needs the header.
  otel-collector-logs =
    let
      url = "http://loki.logs.svc:3100";
      cfg = configOf (withLoki { serviceUrl = url; } { });
      tenants = {
        serviceUrl = url;
        tenants.enabled = true;
      };
    in
    (
      cfg.exporters."otlp_http/logs".logs_endpoint == "${url}/otlp/v1/logs"
      && cfg.service.pipelines.logs.receivers == [ "otlp" ]
      && cfg.service.pipelines.logs.exporters == [ "otlp_http/logs" ]
      &&
        (configOf (
          withLoki {
            serviceUrl = "http://read.logs.svc";
            pushUrl = "${url}/";
          } { }
        )).exporters."otlp_http/logs".logs_endpoint == "${url}/otlp/v1/logs"
      && evalFails (withLoki tenants { })
      && !(evalFails (withLoki tenants { exporters."otlp_http/logs".headers.x-scope-orgid = "team-a"; }))
      && !(evalFails (
        withLoki tenants {
          exporters."otlp_http/logs".headers = [
            {
              name = "X-Scope-OrgID";
              value = "team-a";
            }
          ];
        }
      ))
    )
    || throw "otel-collector logs: ${builtins.toJSON cfg}";

  # prometheusExporter serves the metrics on a Service port the
  # ServiceMonitor scrapes, with one pod in deployment mode at any
  # availability level.
  otel-collector-prometheus-exporter =
    let
      c = clusterWith {
        prometheus = true;
        availability = "node";
        config.prometheusExporter.enabled = true;
      };
      cfg = configOf c;
      monitor = builtins.head (ofKind "ServiceMonitor" (manifests c));
    in
    (
      cfg.exporters.prometheus == {
        endpoint = "0.0.0.0:8889";
        resource_constant_labels.included = [ "*" ];
      }
      && cfg.service.pipelines.metrics.exporters == [ "prometheus" ]
      && (workloadOf "Deployment" c).spec.replicas == 1
      && builtins.elem "prometheus" (servicePortsOf c)
      &&
        map (e: e.port) monitor.spec.endpoints == [
          "metrics"
          "prometheus"
        ]
    )
    || throw "otel-collector prometheus exporter: ${builtins.toJSON monitor}";

  # --config and --set are refused; other flags follow --config.
  otel-collector-owned-args-refused =
    let
      accepted =
        builtins.filter
          (
            arg:
            !(evalFails (
              clusterWith (
                events
                // {
                  config = events.config // {
                    extraArgs = [ arg ];
                  };
                }
              )
            ))
          )
          [
            "--config=/tmp/x.yaml"
            "--config"
            "--set=processors.batch.timeout=1s"
          ];
      args =
        (containerOf (clusterWith {
          config = events.config // {
            extraArgs = [ "--feature-gates=+extension.healthcheck.useComponentStatus" ];
          };
        })).args;
    in
    (
      accepted == [ ]
      &&
        args == [
          "--config=/etc/otelcol-contrib/config.yaml"
          "--feature-gates=+extension.healthcheck.useComponentStatus"
        ]
    )
    || throw "otel-collector extraArgs: accepted ${builtins.toJSON accepted}, args ${builtins.toJSON args}";

  # Daemonset mode renders a DaemonSet and a node-local Service.
  otel-collector-daemonset =
    let
      c = clusterWith {
        traces = false;
        config.mode = "daemonset";
      };
    in
    (
      workloadOf "DaemonSet" c != null
      && workloadOf "Deployment" c == null
      && (serviceOf c).spec.internalTrafficPolicy == "Local"
      && (workloadOf "DaemonSet" c).spec.template.spec.automountServiceAccountToken == false
    )
    || throw "otel-collector daemonset: ${builtins.toJSON (serviceOf c)}";

  # Replicas follow the availability level, except with events on, where
  # the Deployment runs one pod at any level.
  otel-collector-replicas =
    let
      gateway = clusterWith {
        traces = false;
        availability = "node";
      };
      watcher = clusterWith {
        traces = false;
        availability = "node";
        config.events.enabled = true;
      };
    in
    (
      (workloadOf "Deployment" gateway).spec.replicas == 2
      && (workloadOf "Deployment" watcher).spec.replicas == 1
    )
    || throw "otel-collector replicas: ${toString (workloadOf "Deployment" gateway).spec.replicas}";

  # A prometheus dependency adds the Service port and the ServiceMonitor
  # and leaves the pod template unchanged; metrics.enabled = false turns the
  # collector's own metrics off.
  otel-collector-metrics =
    let
      plain = clusterWith events;
      scraped = clusterWith (events // { prometheus = true; });
      off = clusterWith {
        prometheus = true;
        config = events.config // {
          metrics.enabled = false;
        };
      };
    in
    (
      servicePortsOf plain == [
        "otlp-grpc"
        "otlp-http"
      ]
      &&
        servicePortsOf scraped == [
          "otlp-grpc"
          "otlp-http"
          "metrics"
        ]
      && ofKind "ServiceMonitor" (manifests scraped) != [ ]
      && (workloadOf "Deployment" plain).spec.template == (workloadOf "Deployment" scraped).spec.template
      && (configOf off).service.telemetry.metrics == { level = "none"; }
      &&
        servicePortsOf off == [
          "otlp-grpc"
          "otlp-http"
        ]
      && ofKind "ServiceMonitor" (manifests off) == [ ]
    )
    || throw "otel-collector metrics: plain ${builtins.toJSON (servicePortsOf plain)} scraped ${builtins.toJSON (servicePortsOf scraped)}";

  # The down alert fires only when every target of the instance is down or
  # none exists, in either mode, and keeps `namespace` and `service`.
  otel-collector-alerts =
    let
      deployment = alertRulesOf "PrometheusRule" "collector" (
        manifests (clusterWith (events // { prometheus = true; }))
      );
      daemonset = alertRulesOf "PrometheusRule" "collector" (
        manifests (clusterWith {
          prometheus = true;
          traces = false;
          config.mode = "daemonset";
        })
      );
      sel = ''namespace="otel", service="collector"'';
    in
    (
      allSelect sel deployment
      && allSelect sel daemonset
      && builtins.attrNames daemonset == [ "OtelCollectorDown" ]
      &&
        daemonset.OtelCollectorDown.expr
        == "sum by (namespace, service) (up{${sel}}) == 0 or absent(up{${sel}})"
      && alertRulesOf "PrometheusRule" "collector" (manifests (clusterWith events)) == null
    )
    || throw "otel-collector alerts: ${builtins.toJSON daemonset}";
}
