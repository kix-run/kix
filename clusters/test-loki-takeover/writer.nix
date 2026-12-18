# clusters/test-loki-takeover/: taking over a bucket another Loki wrote,
# with its history, under Cilium's default-deny policies.
#
# writer.nix (key `loki-takeover-writer`) runs Loki 3.5.12 (`legacy` in
# `logs`, old-loki.nix) with tenants on and one TSDB period in a Garage
# bucket under the index prefix `loki_index_`, as a Loki installed by
# another tool writes it. reader.nix (key `loki-takeover`) removes it and
# runs the loki package's own release (`loki` in `logs`) on a new claim and
# the same bucket, with the same schema and tenants, `bucketFrom` on the
# period's start, so the instance has no filesystem period, and
# `retention.period = "0s"`, so its compactor deletes nothing it took over.
# common.nix holds what the two share.
#
# The kind run: deploy the writer, push lines as two tenants, call
# `POST /flush`, and scale `deploy/legacy` to 0, which uploads its index as
# it stops. Then deploy the reader on the same kind cluster with --prune
# and read the lines back, each tenant seeing only its own. Prune deletes
# the old pod's network policy with its Deployment, so a pod still
# stopping then cannot reach the bucket: stop it first.
#
# Build:   kix build loki-takeover-writer; kix build loki-takeover
# Kind:    scripts/kind-for-test.sh loki-takeover-writer, then
#          kix deploy loki-takeover --prune --context kind-kix-loki-takeover-writer
#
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
        instances.logs.legacy = {
          package = import ./old-loki.nix { inherit (common) schema; };
          deps.s3Bucket = ref.logs.loki-bucket;
        };
      }
    )
  ];
}
