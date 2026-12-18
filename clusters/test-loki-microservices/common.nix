# What the clusters of clusters/test-loki-microservices/ share. main.nix
# holds the header. `querierMemory` is the queriers' memory limit.
{
  kix,
  packages,
  querierMemory,
}:

let
  approvals = import ../approvals.nix;
in
kix.buildCluster {
  name = "test-loki-microservices";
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
        # Three workers: the cluster's level is `node`.
        cluster.capabilities.multiNode = true;

        instances.kube-system.cilium.package = packages.experimental.cilium;

        # The rpc secret and admin token below are test values only.
        instances.storage = {
          garage = {
            package = packages.experimental.garage;
            deps.prometheus = ref.monitoring.prometheus-operator;
            # One Garage pod holds the test bucket; Loki's components are
            # what this cluster tests.
            availability = "none";
            config = {
              replicas = 1;
              storage.data.size = "2Gi";
            };
          };
          garage-rpc = {
            package = packages.secret;
            aliases = [ "rpcSecret" ];
            config.stringData.secret = "4c6f72656d20697073756d20646f6c6f722073697420616d65742c20636f6e73";
          };
          garage-admin = {
            package = packages.secret;
            aliases = [ "adminToken" ];
            config.stringData.token = "garage-dev-admin-token";
          };
        };

        instances.monitoring = {
          prometheus-operator.package = packages.experimental.prometheus-operator;
          alertmanager = {
            package = packages.experimental.alertmanager;
            availability = "none";
            config.storage.size = "1Gi";
          };
          # Scrapes Loki's PodMonitor under default deny, and evaluates
          # Loki's alert rules.
          prometheus = {
            package = packages.experimental.prometheus;
            availability = "none";
            deps = {
              prometheusOperator = ref.monitoring.prometheus-operator;
              alertmanager = ref.monitoring.alertmanager;
            };
          };
        };

        # Takes the series the rulers record, by remote write. Apart from
        # `monitoring`, where both operators would answer `prometheus`.
        instances.metrics = {
          vm-operator = {
            package = packages.victoria-metrics-operator;
            # prometheus-operator declares them.
            config.prometheusOperatorCRDs = "reference";
          };
          vm-cluster = {
            package = packages.victoria-metrics-cluster;
            availability = "none";
          };
        };

        instances.logs = {
          loki-bucket = {
            package = packages.experimental.garage-bucket;
            deps.accessKey = ref.logs.loki-bucket-key;
          };
          loki-bucket-key = {
            package = packages.secret;
            config = {
              source = ../dev-secrets/garage-uploads-key.sops.yaml;
              keys = [
                "accessKeyId"
                "secretAccessKey"
              ];
            };
          };
          loki = {
            package = packages.experimental.loki-microservices;
            deps = {
              s3Bucket = ref.logs.loki-bucket;
              alertmanager = ref.monitoring.alertmanager;
              prometheus = ref.monitoring.prometheus-operator;
              prometheusServer = ref.metrics.vm-cluster;
            };
            config = {
              bucketFrom = "2024-01-01";
              healthCheck.enabled = true;
              ingester.storage.size = "1Gi";
              indexGateway.storage.size = "1Gi";
              compactor.storage.size = "1Gi";
              ruler.storage.size = "1Gi";
              querier.resources = {
                requests.memory = "128Mi";
                limits.memory = querierMemory;
              };
              # The compactor applies retention and delete requests every
              # few minutes, so the kind run sees a delete honoured soon.
              settings.compactor = {
                compaction_interval = "1m";
                delete_request_cancel_period = "1m";
              };
              tenants = {
                enabled = true;
                overrides.team-a.limits.ingestion_rate_mb = 8;
              };
              rules.team-a.tests.groups = [
                {
                  name = "loki-microservices-test";
                  interval = "30s";
                  rules = [
                    {
                      alert = "LokiMicroservicesTestAlert";
                      expr = "vector(1) > 0";
                      labels.severity = "info";
                      annotations.summary = "Always fires, to test that a ruler runs the rule and reaches Alertmanager.";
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
      }
    )
  ];
}
