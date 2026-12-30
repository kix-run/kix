# clusters/test-stackgres-operator.nix: the StackGres operator with two
# PostgreSQL clusters, under Cilium default-deny.
#
# `data/pg` has one instance, an extension that StackGres downloads, its own
# `postgresql.conf` settings, and a PgBouncer pool. `data/pg14` has a primary
# and a replica on PostgreSQL 14, a major whose `public` schema lets every
# role create objects. A version bump of the operator is tested by
# writing rows into both on the old operator and reading them back on the new
# one (clusters/test-stackgres-operator.data.sh).
#
# Build:  kix build stackgres-operator
# Kind:   scripts/kind-for-test.sh stackgres-operator

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "test-stackgres-operator";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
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
        config = {
          instances = 1;
          instanceProfile.memory = "1Gi";
          extensions = [ { name = "vector"; } ];
          postgresqlConf = {
            max_connections = "120";
            work_mem = "7MB";
          };
          pooling.pgBouncer."pgbouncer.ini".pgbouncer.pool_mode = "transaction";
        };
      };
      instances.data.pg14 = {
        package = packages.experimental.stackgres-cluster;
        config = {
          instances = 2;
          postgres.version = "14";
          instanceProfile.memory = "1Gi";
        };
      };
    }
  ];
}
