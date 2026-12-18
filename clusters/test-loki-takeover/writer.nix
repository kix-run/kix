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
# reader-retention.nix (key `loki-takeover-retention`) then turns
# retention on (720h). The three `-single-tenant` files (keys with the
# suffix `-single-tenant`) do the same with tenants off on both sides.
# common.nix holds what they share.
#
# The kind run: deploy the writer, push lines as two tenants, call
# `POST /flush`, and scale `deploy/legacy` to 0, which uploads its index as
# it stops. Then deploy the reader on the same kind cluster with --prune
# and read the lines back, each tenant seeing only its own. Deploy the
# retention reader and check that the compactor applies retention and the
# lines stay readable. Prune deletes
# the old pod's network policy with its Deployment, so a pod still
# stopping then cannot reach the bucket: stop it first.
#
# Build:   kix build loki-takeover-writer; kix build loki-takeover
# Kind:    scripts/kind-for-test.sh loki-takeover-writer, then
#          kix deploy loki-takeover --prune --context kind-kix-loki-takeover-writer,
#          then kix deploy loki-takeover-retention with the same context
#
{ kix, packages }: (import ./common.nix { inherit kix packages; }).writer { tenants = true; }
