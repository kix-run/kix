# clusters/test-stackgres-database.nix: one stackgres-database on a
# one-instance stackgres-cluster, under Cilium default-deny.
#
# `app/db` creates the role and database `db` on `data/pg` from the SOPS
# file `dev-secrets/swap-fixture-db.sops.yaml`. A version bump of the
# bootstrap image is tested by deploying the old package, writing rows as the
# role, deploying the new one, and reading the rows back after the Job ran
# again.
#
# Build:  kix build test-stackgres-database
# Deploy: SOPS_AGE_KEY_FILE=clusters/dev-secrets/age-key.txt \
#           kix deploy test-stackgres-database --context <kind context>
#         on a kind cluster created with `disableDefaultCNI: true`.

{ kix, packages }:

kix.buildCluster {
  name = "test-stackgres-database";
  modules = [
    kix.flavors.kind
    (
      { ref, ... }:
      {
        networkPolicy.enable = true;

        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;

        instances.stackgres-system.stackgres-operator.package = packages.experimental.stackgres-operator;

        instances.data.pg = {
          package = packages.experimental.stackgres-cluster;
          config.instances = 1;
        };

        instances.app.db = {
          package = packages.experimental.stackgres-database;
          deps.postgres = ref.data.pg;
          deps.password = ref.app.db-password;
        };
        instances.app.db-password = {
          package = packages.secret;
          # Test values only.
          config = {
            source = ./dev-secrets/swap-fixture-db.sops.yaml;
            keys = [ "password" ];
          };
        };
      }
    )
  ];
}
