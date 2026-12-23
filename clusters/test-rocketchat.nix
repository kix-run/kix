# clusters/test-rocketchat.nix: Rocket.Chat on a MongoDB replica set, under
# Cilium default-deny, with every optional dependency wired.
#
# percona-mongodb-operator runs in percona-mongodb-system and a one-member
# percona-mongodb-cluster in `data`. In `chat`, `rocketchat` has a
# percona-mongodb-database, a Garage bucket for uploaded files, and a mail
# server. The mail server is a kix.mkImport with a placeholder address, so mail
# fails and nothing else does. ingress-nginx and a host give the route and
# Rocket.Chat's own address. `rocketchat-small` has none of the optional
# dependencies, so its files go to MongoDB.
#
# prometheus-operator installs the monitoring kinds, and
# test-rocketchat.rules-test.yaml beside this file tests the alert rule.
#
# Build:  kix build rocketchat
# Kind:   scripts/kind-for-test.sh rocketchat
#         The first start creates the schema, so the deploy waits 25m. The
#         kind data pins a Kubernetes 1.36 node image, which is inside the
#         range in percona-mongodb-operator's meta.k8s.supported.
# Log in: the administrator is `admin` with the password
#         `rocketchat-dev-password`.

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  resources = {
    requests = {
      cpu = "250m";
      memory = "1Gi";
    };
    limits = {
      cpu = "2";
      memory = "2Gi";
    };
  };

  # Test values only.
  admin = {
    package = packages.secret;
    aliases = [ "adminCredentials" ];
    config.stringData = {
      username = "admin";
      password = "rocketchat-dev-password";
    };
  };
in
kix.buildCluster {
  name = "test-rocketchat";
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
        instances.ingress-system.ingress-nginx.package = packages.experimental.ingress-nginx;
        instances.percona-mongodb-system.percona-mongodb-operator.package =
          packages.experimental.percona-mongodb-operator;

        instances.data = {
          mongodb = {
            package = packages.experimental.percona-mongodb-cluster;
            deps = {
              systemUsers = ref.data.mongodb-system-users;
              encryptionKey = ref.data.mongodb-encryption-key;
              memberKey = ref.data.mongodb-member-key;
              certificateAuthority = ref.data.mongodb-ca-cert;
            };
            config = {
              caCertificate = builtins.readFile ./dev-secrets/percona-mongodb-ca.crt;
              resources = {
                requests = {
                  cpu = "250m";
                  memory = "1Gi";
                };
                limits = {
                  cpu = "1";
                  memory = "1Gi";
                };
              };
              storage.size = "5Gi";
            };
          };
          mongodb-ca-cert = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/percona-mongodb-ca.sops.yaml;
              keys = [
                "ca.crt"
                "ca.key"
                "tls.crt"
                "tls.key"
              ];
            };
          };
          # Test values only.
          mongodb-system-users = {
            package = packages.secret;
            config.stringData = {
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
          };
          mongodb-member-key = {
            package = packages.secret;
            config.stringData.mongodb-key = "3p7muGo7zOWKmjQzxj0o23OZSUjKg0iZfIC8oVYXL9fJm3kquj/yfwLZZHkZdZiM";
          };
          mongodb-encryption-key = {
            package = packages.secret;
            config.stringData.encryption-key = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";
          };
        };

        instances.storage = {
          garage = {
            package = packages.experimental.garage;
            config.storage.data.size = "2Gi";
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

        instances.chat = {
          rocketchat = {
            package = packages.experimental.rocketchat;
            config = {
              inherit resources;
              ingress.host = "chat.localtest.me";
              mail.from = "chat@localtest.me";
              env.ADMIN_EMAIL = "admin@localtest.me";
            };
          };
          rocketchat-admin = admin;
          rocketchat-db = {
            package = packages.experimental.percona-mongodb-database;
            deps.mongodb = ref.data.mongodb;
            deps.password = ref.chat.rocketchat-db-password;
          };
          rocketchat-db-password = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/rocketchat-db.sops.yaml;
              keys = [ "password" ];
            };
          };
          uploads = {
            package = packages.experimental.garage-bucket;
            deps.accessKey = ref.chat.uploads-key;
          };
          uploads-key = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/garage-uploads-key.sops.yaml;
              keys = [
                "accessKeyId"
                "secretAccessKey"
              ];
            };
          };
          smtp.package = kix.mkImport {
            scope = "namespace";
            out = {
              host = "smtp.localtest.me";
              port = "465";
              tls = "implicit";
              from = "noreply@localtest.me";
              credentials = ref.chat.rocketchat-smtp;
            };
          };
          rocketchat-smtp = {
            package = packages.secret;
            config.stringData = {
              username = "rocketchat";
              password = "smtp-dev-password";
            };
          };
        };

        instances.chat-small = {
          rocketchat-small = {
            package = packages.experimental.rocketchat;
            config = {
              inherit resources;
              ingress.host = "chat-small.localtest.me";
              metrics.enabled = false;
            };
          };
          rocketchat-small-admin = admin;
          rocketchat-small-db = {
            package = packages.experimental.percona-mongodb-database;
            deps.mongodb = ref.data.mongodb;
            deps.password = ref.chat-small.rocketchat-small-db-password;
          };
          rocketchat-small-db-password = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/rocketchat-db.sops.yaml;
              keys = [ "password" ];
            };
          };
        };
      }
    )
  ];
}
