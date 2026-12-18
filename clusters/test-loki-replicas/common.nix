# What the clusters of clusters/test-loki-replicas/ share. three.nix holds
# the header. `replicated` false is the same instance before it moves to
# several replicas: Loki held at one pod (`availability = "none"`) on the
# claim of a `storage` instance in `logs`.
{
  kix,
  packages,
  replicated,
}:

let
  approvals = import ../approvals.nix;
in

let
  cluster = kix.buildCluster {
    name = "test-loki-replicas";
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
              # One Garage pod holds the test bucket; Loki's replicas are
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
          };

          instances.logs = {
            ${if replicated then null else "storage"} = {
              package = packages.persistent-volume-claim;
              config.size = "1Gi";
            };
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
              package = packages.experimental.loki;
            }
            // (
              if replicated then
                { }
              else
                {
                  # One pod on the claim below, as before the move.
                  availability = "none";
                }
            )
            // {
              deps = {
                s3Bucket = ref.logs.loki-bucket;
                alertmanager = ref.monitoring.alertmanager;
                prometheus = ref.monitoring.prometheus-operator;
              };
              config = {
                bucketFrom = "2024-01-01";
                storage.size = "1Gi";
                healthCheck.enabled = true;
                tenants = {
                  enabled = true;
                  overrides.team-a.limits.ingestion_rate_mb = 8;
                };
                rules.team-a.tests.groups = [
                  {
                    name = "loki-replicas-test";
                    interval = "30s";
                    rules = [
                      {
                        alert = "LokiReplicasTestAlert";
                        expr = "vector(1) > 0";
                        labels.severity = "info";
                        annotations.summary = "Always fires, to test that the ruler runs on one of several replicas.";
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
  };

  lokiSet = builtins.head (
    builtins.filter (
      m: m.kind == "StatefulSet" && m.metadata.namespace == "logs" && m.metadata.name == "loki"
    ) cluster.rawManifests
  );
in
assert
  (
    if replicated then
      lokiSet.spec.replicas == 3
      && (builtins.head lokiSet.spec.volumeClaimTemplates).spec.storageClassName == "standard"
    else
      lokiSet.spec.replicas == 1 && !(lokiSet.spec ? volumeClaimTemplates)
  )
  || throw "test-loki-replicas: Loki must run three replicas on claims of class standard, or one on the storage claim (spec: ${
    builtins.toJSON {
      inherit (lokiSet.spec) replicas;
      volumeClaimTemplates = lokiSet.spec.volumeClaimTemplates or null;
    }
  }).";
cluster
