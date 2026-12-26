# clusters/test-percona-mongodb.nix: the MongoDB packages under Cilium
# default-deny, with every option the packages read turned on.
#
# percona-mongodb-operator runs in percona-mongodb-system. In `data`, `mongodb`
# is a one-member percona-mongodb-cluster with metrics, a daily backup and the
# oplog going to an in-cluster S3 store (./s3-test-store.nix), a retention
# count, and entries in each escape hatch. `mongodb-ha` is at availability
# `zone`, so it has three members in three zones, for failover and the rules
# that need more than one. In `apps`, `app-db` is a percona-mongodb-database on
# `mongodb` whose password comes from a SOPS file, and `app-db-ha` one on
# `mongodb-ha` with the `dbOwner` role. A probe Job beside each
# (./mongodb-probe.nix) writes and reads with the credentials it was given and
# checks that it cannot read the `admin` database.
#
# No Prometheus server runs. prometheus-operator installs the kinds, and
# test-percona-mongodb.rules-test.yaml beside this file tests the alert rules.
#
# To take a backup without waiting for the schedule:
#   kubectl -n data create -f - <<EOF
#   apiVersion: psmdb.percona.com/v1
#   kind: PerconaServerMongoDBBackup
#   metadata: { name: manual }
#   spec: { clusterName: mongodb, storageName: main }
#   EOF
#
# Build:  kix build percona-mongodb
# Kind:   scripts/kind-for-test.sh percona-mongodb
#         The kind data pins a Kubernetes 1.36 node image, which is inside the
#         range in percona-mongodb-operator's meta.k8s.supported. It has three
#         workers, each in a zone of its own, for the members of `mongodb-ha`.

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  # Test values only.
  systemUsers = {
    MONGODB_BACKUP_USER = "backup";
    MONGODB_BACKUP_PASSWORD = "backup-dev-password";
    MONGODB_CLUSTER_ADMIN_USER = "clusterAdmin";
    MONGODB_CLUSTER_ADMIN_PASSWORD = "cluster-admin-dev-password";
    MONGODB_CLUSTER_MONITOR_USER = "clusterMonitor";
    MONGODB_CLUSTER_MONITOR_PASSWORD = "cluster-monitor-dev-password";
    MONGODB_DATABASE_ADMIN_USER = "databaseAdmin";
    MONGODB_DATABASE_ADMIN_PASSWORD = "database-admin-dev-password";
    MONGODB_USER_ADMIN_USER = "userAdmin";
    MONGODB_USER_ADMIN_PASSWORD = "user-admin-dev-password";
  };
  encryptionKey = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";
  # Both replica sets have the same CA. cert-manager reads it through the
  # Issuer of each, from the Secret in `certificateAuthority`.
  caCertificate = builtins.readFile ./dev-secrets/percona-mongodb-ca.crt;
  certificateAuthority = {
    package = packages.secret;
    config = {
      source = ./dev-secrets/percona-mongodb-ca.sops.yaml;
      # cert-manager reads the tls.* keys, and the operator the ca.* keys.
      keys = [
        "ca.crt"
        "ca.key"
        "tls.crt"
        "tls.key"
      ];
    };
  };
  memberResources = {
    requests = {
      cpu = "250m";
      memory = "1Gi";
    };
    limits = {
      cpu = "1";
      memory = "1Gi";
    };
  };
in
kix.buildCluster {
  name = "test-percona-mongodb";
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
        instances.cert-manager.cert-manager.package = packages.experimental.cert-manager;
        instances.percona-mongodb-system.percona-mongodb-operator.package =
          packages.experimental.percona-mongodb-operator;

        instances.data = {
          mongodb = {
            package = packages.experimental.percona-mongodb-cluster;
            availability = "none";
            deps = {
              systemUsers = ref.data.mongodb-system-users;
              encryptionKey = ref.data.mongodb-encryption-key;
              memberKey = ref.data.mongodb-member-key;
              certificateAuthority = ref.data.mongodb-ca-cert;
              storageCredentials = ref.data.mongodb-backup-login;
              endpointService = ref.data.s3;
            };
            config = {
              inherit caCertificate;
              resources = memberResources;
              storage.size = "2Gi";
              metrics.interval = "30s";
              backup = {
                destinationPath = "s3://mongodb/backups";
                schedule = "@daily";
                keep = 3;
                extraStorage.forcePathStyle = true;
              };
              settings.operationProfiling = {
                mode = "slowOp";
                slowOpThresholdMs = 200;
              };
              extraSpec.logcollector.enabled = false;
            };
          };
          mongodb-ca-cert = certificateAuthority;
          mongodb-ha-ca-cert = certificateAuthority;
          mongodb-system-users = {
            package = packages.secret;
            config.stringData = systemUsers;
          };
          mongodb-encryption-key = {
            package = packages.secret;
            config.stringData.encryption-key = encryptionKey;
          };
          mongodb-member-key = {
            package = packages.secret;
            config.stringData.mongodb-key = "uox5x/fcdHK/b80jrA0mMkds62KNSRG2HYQkHp0jRua46K0Duic8bEpWkc9ZLBZB";
          };
          mongodb-ha-member-key = {
            package = packages.secret;
            config.stringData.mongodb-key = "RAAsopJZxRicYMDaNXa9h0wLB0KFChRe5zsYn2q5zQtHGg1AuXgIPFxV73jpaWYA";
          };
          mongodb-backup-login = {
            package = packages.secret;
            config.stringData = {
              AWS_ACCESS_KEY_ID = "percona-mongodb-test";
              AWS_SECRET_ACCESS_KEY = "percona-mongodb-test-secret";
            };
          };
          s3 = {
            package = import ./s3-test-store.nix {
              buckets = [ "mongodb" ];
              description = "S3 test store for the MongoDB backups";
            };
            availability = "none";
          };
          # The same login under the key names the store reads.
          s3-root = {
            package = packages.secret;
            aliases = [ "s3RootCredentials" ];
            config.stringData = {
              accessKeyId = "percona-mongodb-test";
              secretAccessKey = "percona-mongodb-test-secret";
            };
          };

          mongodb-ha = {
            package = packages.experimental.percona-mongodb-cluster;
            availability = "zone";
            deps = {
              systemUsers = ref.data.mongodb-system-users;
              encryptionKey = ref.data.mongodb-encryption-key;
              memberKey = ref.data.mongodb-ha-member-key;
              certificateAuthority = ref.data.mongodb-ha-ca-cert;
              storageCredentials = ref.data.mongodb-backup-login;
              endpointService = ref.data.s3;
            };
            config = {
              inherit caCertificate;
              resources = memberResources;
              storage.size = "2Gi";
              backup = {
                destinationPath = "s3://mongodb/backups";
                extraStorage.forcePathStyle = true;
              };
            };
          };
        };

        instances.apps = {
          app-db = {
            package = packages.experimental.percona-mongodb-database;
            deps.mongodb = ref.data.mongodb;
            deps.password = ref.apps.app-db-password;
          };
          app-db-ha = {
            package = packages.experimental.percona-mongodb-database;
            deps.mongodb = ref.data.mongodb-ha;
            deps.password = ref.apps.app-db-password;
            config = {
              database = "app";
              user = "app";
              roles = [ "dbOwner" ];
            };
          };
          app-db-password = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/percona-mongodb-app-db.sops.yaml;
              keys = [ "password" ];
            };
          };
          app = {
            package = import ./mongodb-probe.nix;
            deps.mongodbDatabase = ref.apps.app-db;
          };
          app-ha = {
            package = import ./mongodb-probe.nix;
            deps.mongodbDatabase = ref.apps.app-db-ha;
          };
        };
      }
    )
  ];
}
