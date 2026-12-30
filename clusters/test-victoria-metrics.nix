# clusters/test-victoria-metrics.nix: VictoriaMetrics stack smoke test.
#
# Exercises:
# 1. victoria-metrics-operator builds: CRDs (VM-native + prometheus-operator
#    compat), RBAC, and deployment.
# 2. The operator claims the `prometheus` DI alias: an inline consumer's
#    prometheus.out.mkServiceMonitor / mkPrometheusRule calls render as
#    monitoring.coreos.com CRs, proving the drop-in surface for kix.monitor
#    and app packages.
# 3. victoria-metrics-cluster renders a VMCluster CR with the HA defaults
#    (RF=2, 3x vmstorage, dedup flags, PDBs, anti-affinity) and claims the
#    `prometheusServer` alias: the grafana instance auto-wires its
#    Prometheus datasource from out.serviceUrl with zero config.
# 4. victoria-metrics-agent remote-writes to the cluster's remoteWriteUrl (the
#    dependency edge rides the URL); victoria-metrics-alert wires
#    datasource/remoteWrite/remoteRead through vmCluster.out and discovers
#    its VMAlertmanager by label selector.
# 5. Each VM package renders its alert rules as a PrometheusRule through the
#    operator's builder; test-victoria-metrics.rules-test.yaml runs promtool
#    tests against them (the rules-cluster-victoria-metrics check).
# 6. The stack runs under Cilium default deny: the packages' policies for
#    the operator's pods, and the scrape join's paths from vmagent to every
#    scrape object it selects, the operator's own VMServiceScrapes included.
# 7. prometheus-default-rules works with this operator: it reads the kubelets
#    through VMNodeScrapes, and the policies let vmagent reach them.
# 8. The Alertmanager pair keeps its silences and its notification log on
#    claims, and sends every alert to the web server `alert-receiver`, which
#    prints one line for each alert it gets. Two rules named UpgradeTest differ
#    only in severity, so they must arrive as two groups.
#    test-victoria-metrics.data.sh checks this across an upgrade.
#
# Build:  kix build victoria-metrics
# Kind:   scripts/kind-for-test.sh victoria-metrics
#         Three vmstorage replicas at one CPU each do not fit one kind node
#         on a 4-CPU host. Each node offers all the host's CPUs, so the kind
#         data adds two workers.

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

let
  # Inline consumer standing in for any app package using kix.monitor's
  # builder surface via the `prometheus` alias.
  scrapeConsumerPackage = {
    meta.version = "0.0.0";
    build =
      {
        self,
        scope,
        prometheus,
        ...
      }:
      {
        # Selectorless Service (no pods behind it; this fixture only tests
        # the ServiceMonitor→VMServiceScrape conversion contract). The
        # monitor sources its selector from the Service's labels, the shape
        # monitorSelectorMatchesService enforces.
        service = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "test-consumer";
          labels."app.kubernetes.io/component" = "consumer";
          spec.ports = [
            {
              name = "metrics";
              port = 9100;
            }
          ];
        };

        # PROBE: second Service, identical labels, same port name; the
        # over-match rule must fail this build.
        probeService = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "test-consumer-probe";
          labels."app.kubernetes.io/component" = "probe";
          spec.ports = [
            {
              name = "metrics";
              port = 9101;
            }
          ];
        };

        serviceMonitor = prometheus.out.mkServiceMonitor scope {
          name = "test-consumer";
          spec = {
            selector.matchLabels = self.service.out.selector;
            endpoints = [ { port = "metrics"; } ];
          };
        };

        alertRule = prometheus.out.mkPrometheusRule scope {
          name = "test-consumer";
          spec.groups = [
            {
              name = "test-consumer";
              rules = [
                {
                  alert = "TestConsumerDown";
                  expr = "up{job=\"test-consumer\"} == 0";
                  "for" = "5m";
                  labels.severity = "warning";
                }
              ]
              ++
                map
                  (severity: {
                    alert = "UpgradeTest";
                    expr = "vector(1)";
                    labels = {
                      inherit severity;
                      namespace = "upgrade-test";
                    };
                  })
                  [
                    "warning"
                    "critical"
                  ];
            }
          ];
        };

        # No `self.service` in requires: the monitor's selector carries the
        # Service's store-path context, so the edge is already tracked.
        # (Contrast node-exporter, where the requires entry is load-bearing
        # for the prometheus-absent case.)
        root = {
          resource = self.serviceMonitor;
          requires = [
            self.alertRule
            self.probeService
          ];
        };
      };
  };

  # Alertmanager's receiver. It prints a line of JSON for each alert it gets.
  receiverPackage = {
    meta.version = "0.0.0";
    build =
      {
        self,
        scope,
        kix,
        ...
      }:
      let
        name = scope.instanceName;
        image = (builtins.fromJSON (builtins.readFile ../kix/lib/vocab/images/pins.json)).python;
      in
      {
        script = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          inherit name;
          data."receiver.py" = ''
            import http.server
            import json


            class Receiver(http.server.BaseHTTPRequestHandler):
                def do_POST(self):
                    body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                    for alert in body["alerts"]:
                        line = {
                            "from": self.client_address[0],
                            "group": body["groupLabels"],
                            "status": alert["status"],
                            "labels": alert["labels"],
                        }
                        print(json.dumps(line, sort_keys=True), flush=True)
                    self.send_response(200)
                    self.end_headers()

                def log_message(self, *args):
                    pass


            http.server.ThreadingHTTPServer(("", 8080), Receiver).serve_forever()
          '';
        };
        deployment =
          {
            inherit name;
            spec = {
              replicas = 1;
              selector.matchLabels = scope.selectorLabels;
              template.spec = {
                automountServiceAccountToken = false;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = 1001;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  {
                    inherit name;
                    image = "${image.repository}:${image.tag}@${image.digest}";
                    command = [
                      "python"
                      "/app/receiver.py"
                    ];
                    ports = [ (kix.port "http" 8080) ];
                    resources = {
                      requests = {
                        cpu = "10m";
                        memory = "32Mi";
                      };
                      limits.memory = "64Mi";
                    };
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      capabilities.drop = [ "ALL" ];
                    };
                    readinessProbe.tcpSocket.port = "http";
                  }
                ];
              };
            };
          }
          |> kix.withMounts [
            (kix.mount.configMap self.script {
              name = "script";
              mountPath = "/app";
            })
          ]
          |> scope.mkDeployment;
        service =
          self.deployment
          |> kix.service.fromWorkload {
            inherit name;
            ports = [
              {
                name = "http";
                port = 8080;
                targetPort = "http";
              }
            ];
          }
          |> scope.mkResource;
        root = {
          resource = self.service;
          requires = [ self.deployment ];
        };
      };
  };
in
kix.buildCluster {
  name = "test-victoria-metrics";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
    (
      { ref, ... }:
      {
        networkPolicy = {
          enable = true;
          # The receiver is inside the cluster, and the package opens only
          # addresses outside it.
          platformIntents = {
            alertmanager-to-receiver = {
              namespace = "monitoring-system";
              podSelector."app.kubernetes.io/name" = "vmalertmanager";
              egress = [
                {
                  to = "pods";
                  ports = [
                    {
                      port = 8080;
                      protocol = "TCP";
                    }
                  ];
                }
              ];
            };
            receiver-callers = {
              namespace = "monitoring-system";
              podSelector."app.kubernetes.io/instance" = "alert-receiver";
              ingress = [ { from = "all-pods"; } ];
            };
          };
        };

        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;

        namespaces.monitoring-system = { };

        instances.monitoring-system = {
          vm-operator = {
            package = packages.victoria-metrics-operator;
          };
          vm-cluster = {
            package = packages.victoria-metrics-cluster;
            # The rules test expects VMStorageReplicationLost and
            # VMInsertIncompleteReplication, which render only with more
            # nodes than copies and more than one copy.
            config = {
              replicationFactor = 2;
              vmstorage.replicaCount = 3;
            };
          };
          vm-agent = {
            package = packages.victoria-metrics-agent;
            # The post-deploy probe Job (kix.healthCheck).
            config.healthCheck.enabled = true;
          };
          vm-alert = {
            package = packages.victoria-metrics-alert;
            config.healthCheck.enabled = true;
            # VMAlertmanagerMembersInconsistent renders only with a pair.
            config.alertmanager = {
              replicaCount = 2;
              storage = {
                accessModes = [ "ReadWriteOnce" ];
                resources.requests.storage = "1Gi";
              };
              settings = {
                route = {
                  receiver = "test-receiver";
                  group_by = [
                    "namespace"
                    "alertname"
                    "severity"
                  ];
                  group_wait = "5s";
                  group_interval = "10s";
                  repeat_interval = "12h";
                };
                receivers = [
                  {
                    name = "test-receiver";
                    webhook_configs = [
                      { url = "http://alert-receiver.monitoring-system.svc:8080/"; }
                    ];
                  }
                ];
              };
              # The operator sets utf8-strict-mode itself, and a value here
              # replaces its value.
              extraSpec.extraArgs.enable-feature = "utf8-strict-mode,receiver-name-in-metrics";
            };
          };
          alert-receiver.package = receiverPackage;
          grafana = {
            package = packages.grafana;
            # The auto-wired datasource is VictoriaMetrics, not Prometheus.
            config.prometheusDatasource.name = "VictoriaMetrics";
            # The rename path: drop the entry an older Grafana kept under the
            # default name, which holds the same uid.
            config.deleteDatasources = [ { name = "Prometheus"; } ];
          };
          # Test values only.
          grafana-admin = {
            package = packages.secret;
            aliases = [ "grafanaAdmin" ];
            config.stringData = {
              admin-user = "admin";
              admin-password = "test-only";
            };
          };
          scrape-consumer = {
            package = scrapeConsumerPackage;
          };
          # The general Kubernetes alerts. kind binds the metrics of these four
          # components to 127.0.0.1.
          default-rules = {
            package = packages.experimental.prometheus-default-rules;
            deps.prometheusOperator = ref.monitoring-system.vm-operator;
            config.monitors = {
              etcd.enabled = false;
              kubeControllerManager.enabled = false;
              kubeProxy.enabled = false;
              kubeScheduler.enabled = false;
            };
          };
          kube-state-metrics.package = packages.kube-state-metrics;
        };
      }
    )
  ];
}
