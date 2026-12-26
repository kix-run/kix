# clusters/test-cnpg-restore.nix: cnpg-cluster's `restore` on kind under
# Cilium default-deny.
#
# `pg` archives WAL and base backups to an in-cluster S3 store
# (./s3-test-store.nix) under the folder `data-pg`. `pg-restored` is created
# from that folder and archives its own backups to `data-pg-restored`.
# Until `pg` has a base backup, the restore in `pg-restored`'s first pod
# fails and the pod restarts, so one deploy brings up both:
#
#   scripts/kind-for-test.sh cnpg-restore
#   kix deploy cnpg-restore
#   kubectl -n data exec pg-restored-1 -c postgres -- \
#     psql -At -d app -c 'select count(*) from restore_check'   # 100
#
# CloudNativePG 1.31 restores in an init container of the instance pod, not
# in a Job. So the package's `<name>-backup-egress` policy, which selects
# the instance pods, also covers a restore from a store outside the
# cluster. This was tested on kind, with the store in a container beside the
# cluster and its address in `backup.extraSpec.configuration.endpointURL`.
#
# To restore again, delete the restored Cluster and give
# `pg-restored`'s `backup.serverName` a new folder, because CloudNativePG
# archives only into an empty one. For a point in time, write rows on each
# side of a time and archive the WAL:
#
#   kubectl -n data exec pg-1 -c postgres -- psql -At -d app \
#     -c "insert into restore_check select generate_series(101, 200)" \
#     -c "select now()" -c "select pg_sleep(3)" \
#     -c "insert into restore_check select generate_series(201, 300)" \
#     -c "select pg_switch_wal()"
#
# Then restore with `restore.targetTime` set to the time it printed: the
# count is 200. Without it, the restore replays all WAL and the count is
# 300.
#
# Each PostgreSQL instance requests 250m of CPU instead of the package's
# one core.

{ kix, packages }:

let
  approvals = import ./approvals.nix;
  # Test keys for the in-cluster store, which reads them as its root user
  # and the Clusters' backups as their S3 credentials.
  s3Credentials = {
    accessKeyId = "cnpg-test";
    secretAccessKey = "cnpg-test-secret";
  };
  small = {
    instances = 1;
    storage.size = "1Gi";
    resources.requests.cpu = "250m";
  };
in
kix.buildCluster {
  name = "test-cnpg-restore";
  modules = [
    (approvals.cilium { })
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
        instances.cert-manager.cert-manager.package = packages.experimental.cert-manager;
        instances.cnpg-system = {
          cnpg-operator.package = packages.cnpg-operator;
          cnpg-barman-cloud.package = packages.experimental.cnpg-barman-cloud;
        };

        instances.data = {
          s3-credentials = {
            package = packages.secret;
            aliases = [
              "storageCredentials"
              "s3RootCredentials"
            ];
            # Test values only.
            config.stringData = s3Credentials;
          };
          s3.package = import ./s3-test-store.nix {
            buckets = [ "cnpg" ];
            description = "S3 test store for the CloudNativePG restore";
          };
          pg = {
            package = packages.cnpg-cluster;
            deps.endpointService = ref.data.s3;
            config = small // {
              extraSpec.bootstrap.initdb.postInitApplicationSQL = [
                "CREATE TABLE restore_check (id integer PRIMARY KEY)"
                "INSERT INTO restore_check SELECT generate_series(1, 100)"
              ];
              backup = {
                destinationPath = "s3://cnpg/data";
                serverName = "data-pg";
                schedule = "@weekly";
              };
            };
          };
          pg-restored = {
            package = packages.cnpg-cluster;
            deps.endpointService = ref.data.s3;
            config = small // {
              backup = {
                destinationPath = "s3://cnpg/data";
                serverName = "data-pg-restored";
                schedule = "@weekly";
              };
              restore.serverName = "data-pg";
            };
          };
        };
      }
    )
  ];
}
