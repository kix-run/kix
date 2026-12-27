# clusters/test-cnpg.nix: the CloudNativePG packages under Cilium
# default-deny, with every option the packages read turned on.
#
# cnpg-operator and cnpg-barman-cloud run in cnpg-system, and cert-manager
# issues the plugin's certificates. In `data`, `pg` is a one-instance
# cnpg-cluster with metrics (a PodMonitor through prometheus-operator), an
# extraSpec parameter, and backups: WAL archiving and a weekly ScheduledBackup to
# an in-cluster S3 store (./s3-test-store.nix) wired as its endpointService,
# with retention and WAL compression. `pg-replicated` runs two instances,
# which turns on the operator's PodDisruptionBudgets. `pg-pooler` is a
# cnpg-pooler in front of `pg` with metrics and a PgBouncer parameter.
# `app-db` is a cnpg-database on that pooler, so its role and database are
# created on `pg` and its `out.host` is the pooler's Service; it has an
# extension by name and one with a version range: `vector`, which `pg`
# mounts from CloudNativePG's pgvector extension image on its minimal
# operand image, so Kix checks the image's version against the range when
# it builds. Metabase reads it
# through `deps.database`, which under default deny gives Metabase egress
# to the pooler and the pooler egress to the PostgreSQL pods on TCP 5432.
# `pg-imported` copies `pg`'s `app` database when it is created, as from a
# server Kix does not manage: `pg-source` is a service-ref for `pg-rw`, and
# `pg-app` and `pg-ca` are secret-refs for the Secrets the operator makes
# for `pg`, so the import signs in as `app` and checks `pg`'s certificate
# (verify-full). `pg` creates the table `import_check` with 100 rows, and
# after the deploy `pg-imported` should hold the same:
#   kubectl -n data exec pg-imported-1 -c postgres -- \
#     psql -At -d app -c 'select count(*) from import_check'
# Its superuser signs in with the password of `pg-imported-superuser`.
#
# `owner-db` and `events-db` are cnpg-databases on `pg-replicated` with no
# password dependency. `owner-db` is the database and owner that the
# operator made with the Cluster, so its credentials are the Secret
# `pg-replicated-app`. `events-db` gets a role of its own, whose password the
# operator writes to `data-events-db-password`.
#
# Each PostgreSQL instance requests 250m of CPU instead of the package's
# one core, so the four instances and their Jobs fit on a 4-core kind node.
#
# Build:  kix build cnpg
# Kind:   scripts/kind-for-test.sh cnpg
#         The kind data pins a Kubernetes 1.36 node image. kind's default
#         image is newer than the range in cnpg-operator's meta.k8s.supported.

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

let
  # Test keys for the in-cluster store, which reads them as its root user
  # and pg's backups as their S3 credentials.
  s3Credentials = {
    accessKeyId = "cnpg-test";
    secretAccessKey = "cnpg-test-secret";
  };
in
kix.buildCluster {
  name = "test-cnpg";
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
        instances.monitoring.prometheus-operator.package = packages.experimental.prometheus-operator;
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
            description = "S3 test store for the CloudNativePG backups";
          };
          pg = {
            package = packages.cnpg-cluster;
            deps.endpointService = ref.data.s3;
            config = {
              storage.size = "1Gi";
              resources.requests.cpu = "250m";
              metrics.enabled = true;
              # The minimal image ships no pgvector, so `vector` comes from
              # its own extension image.
              image = {
                tag = "18.7-minimal-trixie";
                digest = "sha256:84dec7a9ef8f378ce785742f66dd5659ebcae8674c062298e74d8d3672dfebab";
              };
              extensions = [
                {
                  name = "pgvector";
                  image = {
                    repository = "ghcr.io/cloudnative-pg/pgvector";
                    tag = "0.8.5-18-trixie";
                    digest = "sha256:dcf7f7ebc7f11a5c21cdbad66dfc52b91c6beed8287ae18ff683fdca53729aa2";
                  };
                  provides.vector = "0.8.5";
                }
              ];
              extraSpec.postgresql.parameters.max_connections = "50";
              # Rows for pg-imported to copy, owned by the role it signs in as.
              extraSpec.bootstrap.initdb.postInitApplicationSQL = [
                "CREATE TABLE import_check (id integer PRIMARY KEY)"
                "INSERT INTO import_check SELECT generate_series(1, 100)"
                "ALTER TABLE import_check OWNER TO app"
              ];
              backup = {
                destinationPath = "s3://cnpg/data";
                schedule = "@weekly";
                retention = "7d";
                extraSpec.configuration.wal.compression = "gzip";
              };
            };
          };
          pg-pooler = {
            package = packages.experimental.cnpg-pooler;
            deps.postgres = ref.data.pg;
            config = {
              metrics.enabled = true;
              extraSpec.pgbouncer.parameters.max_client_conn = "200";
            };
          };
          pg-source = {
            package = packages.experimental.service-ref;
            config = {
              name = "pg-rw";
              selector = {
                "cnpg.io/cluster" = "pg";
                "cnpg.io/podRole" = "instance";
              };
              ports = [ { port = 5432; } ];
            };
          };
          pg-app = {
            package = packages.secret-ref;
            config.keys = [ "password" ];
          };
          pg-ca = {
            package = packages.secret-ref;
            config.keys = [ "ca.crt" ];
          };
          pg-imported = {
            package = packages.cnpg-cluster;
            deps = {
              importSource = ref.data.pg-source;
              importPassword = ref.data.pg-app;
              importCa = ref.data.pg-ca;
              superuserPassword = ref.data.pg-imported-superuser;
            };
            config = {
              instances = 1;
              storage.size = "1Gi";
              resources.requests.cpu = "250m";
              import = {
                databases = [ "app" ];
                user = "app";
                sourceDatabase = "app";
              };
            };
          };
          pg-imported-superuser = {
            package = packages.secret;
            # Test values only.
            config.stringData = {
              username = "postgres";
              password = "cnpg-test-superuser";
            };
          };
          pg-replicated = {
            package = packages.cnpg-cluster;
            config = {
              instances = 2;
              storage.size = "1Gi";
              resources.requests.cpu = "250m";
            };
          };
          app-db = {
            package = packages.experimental.cnpg-database;
            deps = {
              postgres = ref.data.pg-pooler;
              password = ref.data.app-db-password;
            };
            config = {
              database = "app";
              user = "app_user";
              extensions = [
                "citext"
                {
                  name = "vector";
                  minVersion = "0.7";
                }
              ];
            };
          };
          app-db-password = {
            package = packages.secret;
            # Test values only.
            config = {
              source = ./dev-secrets/cnpg-app-db.sops.yaml;
              keys = [ "password" ];
            };
          };
          owner-db = {
            package = packages.experimental.cnpg-database;
            deps.postgres = ref.data.pg-replicated;
            config = {
              database = "app";
              user = "app";
              extensions = [ "citext" ];
            };
          };
          events-db = {
            package = packages.experimental.cnpg-database;
            deps.postgres = ref.data.pg-replicated;
          };
          metabase = {
            package = packages.experimental.metabase;
            deps.database = ref.data.app-db;
          };
          metabase-encryption-key = {
            package = packages.secret;
            aliases = [ "encryptionKey" ];
            # Test values only.
            config.stringData.key = "0123456789abcdef0123456789abcdef";
          };
        };
      }
    )
  ];
}
