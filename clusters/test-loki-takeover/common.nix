# What the clusters of clusters/test-loki-takeover/ share: Cilium
# enforcing default deny, one Garage pod in `storage`, and in `logs` the
# bucket both Loki instances use, with its key from the SOPS file
# test-loki-bucket.nix uses. `writer` and `reader` build the two sides.
# writer.nix holds the header.
{ kix, packages }:
let
  approvals = import ../approvals.nix;
in
rec {
  # The bucket's schema: one TSDB period with the index prefix the Loki
  # Helm chart writes, `loki_index_`, as a bucket from another install has.
  schema = [
    {
      from = "2024-04-01";
      store = "tsdb";
      object_store = "s3";
      schema = "v13";
      index = {
        prefix = "loki_index_";
        period = "24h";
      };
    }
  ];

  modules = [
    (approvals.cilium { })
    (
      { ref, ... }:
      {
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        networkPolicy.enable = true;
        instances.kube-system.cilium.package = packages.experimental.cilium;

        # The rpc secret and admin token below are test values only.
        instances.storage = {
          garage = {
            package = packages.experimental.garage;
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
        };
      }
    )
  ];

  # Loki 3.5.12 (`legacy` in `logs`) writing the bucket, with tenants on
  # or off.
  writer =
    { tenants }:
    kix.buildCluster {
      name = "test-loki-takeover";
      modules = modules ++ [
        kix.flavors.kind
        (
          { ref, ... }:
          {
            instances.logs.legacy = {
              package = import ./old-loki.nix { inherit schema tenants; };
              deps.s3Bucket = ref.logs.loki-bucket;
            };
          }
        )
      ];
    };

  # The loki package (`loki` in `logs`) on a new claim and the same bucket,
  # with the writer's schema and tenant setting and the given retention.
  reader =
    { tenants, retention }:
    kix.buildCluster {
      name = "test-loki-takeover";
      modules = modules ++ [
        kix.flavors.kind
        (
          { ref, ... }:
          {
            instances.logs = {
              storage = {
                package = packages.persistent-volume-claim;
                config.size = "1Gi";
              };
              loki = {
                package = packages.experimental.loki;
                deps.s3Bucket = ref.logs.loki-bucket;
                config = {
                  tenants.enabled = tenants;
                  bucketFrom = "2024-04-01";
                  settings.schema_config.configs = schema;
                  retention.period = retention;
                };
              };
            };
          }
        )
      ];
    };
}
