# clusters/test-glitchtip.nix: GlitchTip on PostgreSQL, under Cilium
# default-deny, with every optional dependency and with none.
#
# cnpg-operator runs a cnpg-cluster in `data`. In `errors`, `glitchtip` runs
# two pods on two nodes, with a Garage bucket for uploaded files, a Valkey, an administrator,
# and a mail server that keeps what it receives (./mail-test-server.nix). Envoy
# Gateway gives it the route, and Prometheus scrapes it. In `errors-small`,
# `glitchtip-small` keeps its files on a claim and has no optional dependency
# but the route, so its queue is in PostgreSQL. It has no users, and its uptime
# monitors are off.
#
# test-glitchtip.rules-test.yaml beside this file tests the alert rule.
#
# Build:  kix build glitchtip
# Kind:   scripts/kind-for-test.sh glitchtip
# Check:  scripts/kind-glitchtip.py sends an event with the Sentry SDK and
#         looks for its issue and its mail, also while pods go away.
# Log in: admin@example.org with the password glitchtip-dev-password.

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  # Test values only.
  secretKey = {
    package = packages.secret;
    aliases = [ "secretKey" ];
    config.stringData.key = "glitchtip-dev-secret-key-0123456789abcdef";
  };
  databasePassword = {
    package = packages.secret;
    config = {
      source = ./dev-secrets/glitchtip-db.sops.yaml;
      keys = [ "password" ];
    };
  };
in
kix.buildCluster {
  name = "test-glitchtip";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
    (
      { ref, ... }:
      {
        networkPolicy.enable = true;
        # Three kind nodes, so that the two pods of `glitchtip` are apart.
        cluster.capabilities.multiNode = true;

        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;
        instances.cnpg-system.cnpg-operator.package = packages.cnpg-operator;
        instances.monitoring = {
          prometheus-operator.package = packages.experimental.prometheus-operator;
          prometheus.package = packages.experimental.prometheus;
        };

        instances.envoy-gateway-system = {
          gateway-api.package = packages.experimental.gateway-api;
          envoy-gateway-controller.package = packages.experimental.envoy-gateway-controller;
        };
        instances.edge.envoy-gateway = {
          package = packages.experimental.envoy-gateway;
          config.listeners = [
            {
              name = "http";
              port = 80;
              protocol = "HTTP";
              allowedRoutes.namespaces.from = "All";
            }
          ];
        };

        instances.data.postgres = {
          package = packages.cnpg-cluster;
          config.extraSpec.postgresql.parameters.max_locks_per_transaction = "512";
        };

        instances.storage = {
          garage = {
            package = packages.experimental.garage;
            config = {
              replicas = 1;
              storage.data.size = "2Gi";
            };
          };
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

        instances.errors = {
          glitchtip = {
            package = packages.experimental.glitchtip;
            availability = "node";
            config = {
              ingress.host = "errors.localtest.me";
              mail.from = "errors@example.org";
              metrics.enabled = true;
            };
          };
          glitchtip-key = secretKey;
          glitchtip-admin = {
            package = packages.secret;
            aliases = [ "adminCredentials" ];
            config.stringData = {
              email = "admin@example.org";
              password = "glitchtip-dev-password";
            };
          };
          glitchtip-db = {
            package = packages.experimental.cnpg-database;
            deps.postgres = ref.data.postgres;
            deps.password = ref.errors.glitchtip-db-password;
          };
          glitchtip-db-password = databasePassword;
          uploads = {
            package = packages.experimental.garage-bucket;
            deps.accessKey = ref.errors.uploads-key;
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
          valkey.package = packages.valkey;
          valkey-password = {
            package = packages.secret;
            aliases = [ "valkeyPassword" ];
            config.stringData.password = "glitchtip-dev-valkey-password";
          };
          mail.package = import ./mail-test-server.nix;
          mail-login = {
            package = packages.secret;
            aliases = [ "mailLogin" ];
            config.stringData = {
              username = "glitchtip";
              password = "mail-dev-password";
            };
          };
        };

        instances.errors-small = {
          glitchtip-small = {
            package = packages.experimental.glitchtip;
            config = {
              ingress.host = "errors-small.localtest.me";
              uptimeMonitoring = false;
            };
          };
          glitchtip-small-key = secretKey;
          glitchtip-small-files = {
            package = packages.persistent-volume-claim;
            aliases = [ "storage" ];
            config.size = "1Gi";
          };
          glitchtip-small-db = {
            package = packages.experimental.cnpg-database;
            deps.postgres = ref.data.postgres;
            deps.password = ref.errors-small.glitchtip-small-db-password;
          };
          glitchtip-small-db-password = databasePassword;
        };
      }
    )
  ];
}
