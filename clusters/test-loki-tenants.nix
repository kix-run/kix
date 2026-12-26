# clusters/test-loki-tenants.nix: Loki with tenants, per-tenant limits,
# and ruler rules, under Cilium's default-deny policies.
#
# In `monitoring`: prometheus-operator, which renders every instance's
# monitors and alert rules, and an Alertmanager, which receives
# the ruler's alerts. In `metrics`: victoria-metrics-operator with a
# victoria-metrics-cluster, which answers `prometheusServer` and takes the
# recording rules' series through remote write. In `logs`: Loki on a 1Gi
# claim with `tenants.enabled`, limits for `team-a` and `team-b`, queries
# across tenants on, and rules for `team-a`: an alert that always fires and
# a recording rule over the tenant's own logs. loki-logs ships every pod's
# logs as `team-a`. Grafana in `grafana` reads both tenants through one
# datasource.
#
# What the kind run checks: the alert `LokiTenantsTestAlert` reaches
# Alertmanager's API, the series `kix_test:loki_lines:count1m` reaches
# vmselect, a push as `team-b` reads back as `team-b` and not as `team-a`,
# and Grafana's Loki datasource answers its health check.
#
#   kubectl -n logs exec sts/loki -- wget -qO- --header 'X-Scope-OrgID: team-a' \
#     localhost:3100/prometheus/api/v1/rules
#
# Build:  kix build loki-tenants
# Kind:   scripts/kind-for-test.sh loki-tenants
#
{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

let
  cluster = kix.buildCluster {
    name = "test-loki-tenants";
    modules = [
      (approvals.cilium { })
      (approvals.vectorAgent {
        namespace = "logs";
        name = "loki-logs";
      })
      kix.flavors.kind

      (
        { ref, ... }:
        {
          # kind runs with the default CNI disabled, so the managed cilium
          # instance fills the cni role and enforces the policies Kix
          # derives.
          cluster.roles.cni = {
            binding = "absent";
            provider = null;
          };
          networkPolicy.enable = true;
          instances.kube-system.cilium.package = packages.experimental.cilium;

          instances.monitoring = {
            prometheus-operator.package = packages.experimental.prometheus-operator;
            alertmanager = {
              package = packages.experimental.alertmanager;
              config.storage.size = "1Gi";
            };
          };

          # Apart from `monitoring`, where both operators would answer
          # `prometheus`.
          instances.metrics = {
            vm-operator = {
              package = packages.victoria-metrics-operator;
              # prometheus-operator declares them.
              config.prometheusOperatorCRDs = "reference";
            };
            vm-cluster.package = packages.victoria-metrics-cluster;
          };

          instances.logs = {
            storage = {
              package = packages.persistent-volume-claim;
              config.size = "1Gi";
            };
            loki = {
              package = packages.experimental.loki;
              deps = {
                alertmanager = ref.monitoring.alertmanager;
                prometheusServer = ref.metrics.vm-cluster;
                prometheus = ref.monitoring.prometheus-operator;
              };
              config = {
                healthCheck.enabled = true;
                tenants = {
                  enabled = true;
                  overrides = {
                    team-a.retention = {
                      period = "720h";
                      streams = [
                        {
                          selector = ''{namespace="kube-system"}'';
                          period = "24h";
                        }
                      ];
                    };
                    team-b.limits.ingestion_rate_mb = 8;
                  };
                };
                settings.querier.multi_tenant_queries_enabled = true;
                rules.team-a.tests.groups = [
                  {
                    name = "loki-tenants-test";
                    interval = "30s";
                    rules = [
                      {
                        alert = "LokiTenantsTestAlert";
                        expr = "vector(1) > 0";
                        labels.severity = "info";
                        annotations.summary = "Always fires, to test that Loki's ruler reaches Alertmanager.";
                      }
                      {
                        record = "kix_test:loki_lines:count1m";
                        expr = ''sum(count_over_time({namespace=~".+"}[1m]))'';
                      }
                    ];
                  }
                ];
              };
            };
            loki-logs = {
              package = packages.experimental.loki-logs;
              deps.prometheus = ref.monitoring.prometheus-operator;
              config.settings.sinks.loki.tenant_id = "team-a";
            };
          };

          instances.grafana = {
            grafana = {
              package = packages.grafana;
              deps = {
                loki = ref.logs.loki;
                prometheus = ref.monitoring.prometheus-operator;
              };
              config.lokiDatasource.tenants = [
                "team-a"
                "team-b"
              ];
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
          };
        }
      )
    ];
  };

  configMap =
    ns: name:
    builtins.head (
      builtins.filter (
        m: m.kind == "ConfigMap" && m.metadata.namespace == ns && m.metadata.name == name
      ) cluster.rawManifests
    );
  lokiConfig = builtins.fromJSON (configMap "logs" "loki-config").data."config.yaml";
  datasources =
    (builtins.fromJSON (configMap "grafana" "grafana-datasources").data."datasources.yaml").datasources;
  lokiDs = builtins.head (builtins.filter (d: d.type == "loki") datasources);
in
assert
  lokiConfig.auth_enabled
  && lokiConfig.ruler.storage.type == "local"
  &&
    builtins.match "http://_web\\._tcp\\.alertmanager\\.monitoring\\.svc\\..*/" lokiConfig.ruler.alertmanager_url
    != null
  &&
    builtins.match "http://vminsert-vm-cluster\\.metrics\\.svc\\..*:8480/insert/0/prometheus/api/v1/write" lokiConfig.ruler.remote_write.clients.prometheusServer.url
    != null
  || throw "test-loki-tenants: Loki must have auth on, read rules from local files, send alerts to the alertmanager's SRV name, and remote-write to vminsert (ruler: ${
    builtins.toJSON (lokiConfig.ruler or null)
  }).";
assert
  lokiDs.secureJsonData.httpHeaderValue1 == "team-a|team-b"
  || throw "test-loki-tenants: Grafana's Loki datasource must send both tenants (datasource: ${builtins.toJSON lokiDs}).";
cluster
