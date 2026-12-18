# clusters/test-loki-takeover/reader.nix: the loki package reading the
# bucket writer.nix filled. writer.nix holds the header.
{ kix, packages }:

let
  common = import ./common.nix { inherit packages; };
in

kix.buildCluster {
  name = "test-loki-takeover";
  modules = common.modules ++ [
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
              tenants.enabled = true;
              bucketFrom = "2024-04-01";
              settings.schema_config.configs = common.schema;
              retention.period = "0s";
            };
          };
        };
      }
    )
  ];
}
