# clusters/test-loki.nix: Loki alone on one claim, for upgrade tests.
#
# Loki runs in `logs` with its storage on a 2Gi claim. Nothing else reads
# Loki, so a check against its HTTP API (`/ready`, a labels query, a push)
# is the whole test.
#
# Build:  kix build loki
# Deploy: kix deploy loki --context <kind context>
#         on a kind cluster created with `kind create cluster`.

{ kix, packages }:

kix.buildCluster {
  name = "test-loki";
  modules = [
    kix.flavors.kind
    {
      instances.logs = {
        storage = {
          package = packages.persistent-volume-claim;
          config.size = "2Gi";
        };
        loki.package = packages.experimental.loki;
      };
    }
  ];
}
