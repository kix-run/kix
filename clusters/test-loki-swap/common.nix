# What the builds of clusters/test-loki-swap/ share. monolithic.nix holds
# the header. `microservices` chooses the package that answers `loki`:
# loki-microservices when true, loki when false. Everything else, the Loki
# settings included, is the same in both. `kind` adds Cilium and default
# deny for the kind run. The loki-swap check builds the clusters without
# them, because Nix alone cannot render Cilium's Helm chart.
{
  kix,
  packages,
  microservices,
  kind,
}:

let
  approvals = import ../approvals.nix;

  # The settings a swap must keep: the bucket, the day the bucket period
  # starts, tenants, retention, and the rules.
  lokiConfig = {
    bucketFrom = "2024-01-01";
    healthCheck.enabled = true;
    retention.period = "720h";
    tenants = {
      enabled = true;
      overrides.team-a.limits.ingestion_rate_mb = 8;
    };
    settings = {
      # Grafana's data source reads both tenants in one query.
      querier.multi_tenant_queries_enabled = true;
      # The compactor applies delete requests within minutes, so the kind
      # run sees one honoured before the swap back to the loki package.
      compactor = {
        compaction_interval = "1m";
        delete_request_cancel_period = "1m";
      };
    };
    rules.team-a.tests.groups = [
      {
        name = "loki-swap-test";
        interval = "30s";
        rules = [
          {
            alert = "LokiSwapTestAlert";
            expr = "vector(1) > 0";
            labels.severity = "info";
            annotations.summary = "Always fires, to test that a ruler runs the rule after the swap.";
          }
        ];
      }
    ];
  };
in
kix.buildCluster {
  name = "test-loki-swap";
  modules = [
    (approvals.vectorAgent {
      namespace = "logs";
      name = "loki-logs";
    })
    kix.flavors.kind
    (import ./consumer.nix { inherit packages; })
  ]
  ++ (
    if kind then
      [
        (approvals.cilium { })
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
        }
      ]
    else
      [ ]
  )
  ++ [
    (
      { ref, ... }:
      {
        # Three workers: the cluster's level is `node`.
        cluster.capabilities.multiNode = true;

        # The rpc secret and admin token below are test values only.
        instances.storage = {
          garage = {
            package = packages.experimental.garage;
            # One Garage pod holds the test bucket; the swap is what this
            # cluster tests.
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
            package =
              if microservices then packages.experimental.loki-microservices else packages.experimental.loki;
            deps = {
              s3Bucket = ref.logs.loki-bucket;
              alertmanager = ref.monitoring.alertmanager;
              prometheus = ref.monitoring.prometheus-operator;
            };
            config =
              lokiConfig
              // (
                if microservices then
                  {
                    ingester.storage.size = "1Gi";
                    indexGateway.storage.size = "1Gi";
                    compactor.storage.size = "1Gi";
                    ruler.storage.size = "1Gi";
                  }
                else
                  { storage.size = "1Gi"; }
              );
          };
        };
      }
    )
  ];
}
