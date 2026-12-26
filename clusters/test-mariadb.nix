# clusters/test-mariadb.nix: the MariaDB packages under Cilium default-deny.
#
# mariadb-operator runs in mariadb-system. In `data`, `mariadb` is a single
# mariadb-cluster server with metrics and backups to a Garage bucket.
# `mariadb-ha` is at availability `zone`, so it has three servers in three
# zones, with backups, archived binary logs, and replica recovery. In `apps`,
# `app-db` is a mariadb-database on `mariadb`, and `app-db-ha` one on
# `mariadb-ha` that requires TLS. A probe Job beside each (./mysql-probe.nix)
# writes and reads with the credentials it was given.
#
# No Prometheus server runs. prometheus-operator installs the kinds, and
# test-mariadb.rules-test.yaml beside this file tests the alert rules.
#
# To take a backup without waiting for the schedule:
#   kubectl -n data patch physicalbackup mariadb-ha-backup --type merge \
#     -p '{"spec":{"schedule":{"onDemand":"1"}}}'
#
# Build:  kix build mariadb
# Kind:   scripts/kind-for-test.sh mariadb
#         It has three workers, each in a zone of its own, for the servers of
#         `mariadb-ha`.

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  # Small enough for three servers on a laptop.
  serverResources = {
    requests = {
      cpu = "100m";
      memory = "512Mi";
    };
    limits = {
      cpu = "1";
      memory = "512Mi";
    };
  };
  bucketKey = {
    package = packages.secret;
    config = {
      source = ./dev-secrets/garage-uploads-key.sops.yaml;
      keys = [
        "accessKeyId"
        "secretAccessKey"
      ];
    };
  };
in
kix.buildCluster {
  name = "test-mariadb";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
    (
      { ref, ... }:
      {
        networkPolicy.enable = true;
        cluster.capabilities.multiNode = true;
        cluster.capabilities.availabilityZones = [
          "a"
          "b"
          "c"
        ];

        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;
        instances.monitoring.prometheus-operator.package = packages.experimental.prometheus-operator;
        instances.mariadb-system.mariadb-operator.package = packages.experimental.mariadb-operator;

        instances.storage = {
          garage = {
            package = packages.experimental.garage;
            availability = "none";
            config = {
              replicas = 1;
              storage.data.size = "5Gi";
            };
          };
          # Test values only.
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

        instances.data = {
          mariadb-passwords = {
            package = packages.secret;
            # Test values only.
            config.stringData = {
              root-password = "root-dev-password";
              replication-password = "replication-dev-password";
              metrics-password = "metrics-dev-password";
            };
          };
          mariadb-bucket = {
            package = packages.experimental.garage-bucket;
            deps.accessKey = ref.data.mariadb-bucket-key;
          };
          mariadb-bucket-key = bucketKey;

          mariadb = {
            package = packages.experimental.mariadb-cluster;
            availability = "none";
            deps.systemPasswords = ref.data.mariadb-passwords;
            deps.s3Bucket = ref.data.mariadb-bucket;
            config = {
              resources = serverResources;
              storage.size = "2Gi";
              metrics.interval = "30s";
              settings = {
                max_connections = 80;
                slow_query_log = true;
              };
              backup = {
                schedule = "0 2 * * *";
                retention = "7d";
              };
              extraSpec.timeZone = "UTC";
            };
          };

          mariadb-ha = {
            package = packages.experimental.mariadb-cluster;
            availability = "zone";
            deps.systemPasswords = ref.data.mariadb-passwords;
            deps.s3Bucket = ref.data.mariadb-bucket;
            config = {
              resources = serverResources;
              storage.size = "2Gi";
              backup.retention = "7d";
            };
          };
        };

        instances.apps = {
          app-db = {
            package = packages.experimental.mariadb-database;
            deps.mariadb = ref.data.mariadb;
            deps.password = ref.apps.app-db-password;
          };
          app-db-ha = {
            package = packages.experimental.mariadb-database;
            deps.mariadb = ref.data.mariadb-ha;
            deps.password = ref.apps.app-db-password;
            config = {
              database = "app";
              user = "app";
              requireTLS = true;
            };
          };
          app-db-password = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/mariadb-app-db.sops.yaml;
              keys = [ "password" ];
            };
          };
          app = {
            package = import ./mysql-probe.nix { };
            deps.mysqlDatabase = ref.apps.app-db;
          };
          app-ha = {
            package = import ./mysql-probe.nix { tls = true; };
            deps.mysqlDatabase = ref.apps.app-db-ha;
          };
        };
      }
    )
  ];
}
