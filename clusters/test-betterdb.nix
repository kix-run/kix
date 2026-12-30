# clusters/test-betterdb.nix: BetterDB Monitor on kind, under Cilium's
# default deny, against the valkey package in both of its modes.
#
# The betterdb namespace runs a standalone valkey (one pod) and a BetterDB
# with every optional dependency: a stackgres-database for its storage,
# prometheus-operator for the ServiceMonitor and alerts, which a Prometheus
# server in `monitoring` scrapes and evaluates, and an
# ingress-nginx route on betterdb.localtest.me, a name that resolves to
# 127.0.0.1. The route serves plain http, so AUTH_PUBLIC_URL is an http URL
# and session cookies are not marked Secure. Its owner comes from a SOPS
# bootstrapAdmin secret (owner@betterdb.localtest.me), so the route opens
# with sign-up closed.
#
# The betterdb-sentinel namespace runs a valkey with Sentinel (three pods)
# and a BetterDB with storageType = "memory" and no database, which raises
# the `memoryStorage` warning. A plain-text bootstrapAdmin creates its owner
# on every start, which lets it take the route on
# betterdb-sentinel.localtest.me. BetterDB connects to the Sentinel port
# there and registers the primary and both replicas, and takes the Valkey's
# memory limit from DB_MEMORY_LIMIT_BYTES.
#
# Build:   kix build betterdb
# Kind:    scripts/kind-for-test.sh betterdb
# Reach:   kubectl -n ingress-system port-forward svc/ingress-nginx 8080:80
#          curl -H 'Host: betterdb.localtest.me' localhost:8080/api/health/live
# Scrape:  kubectl -n monitoring port-forward svc/prometheus 9090:9090
#          curl 'localhost:9090/api/v1/targets?state=active'
#          (both BetterDB targets up; the rules list the BetterDB alerts)

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  # Test values only; they protect nothing.
  secrets = {
    valkey-password = {
      package = packages.secret;
      aliases = [ "valkeyPassword" ];
      config.stringData.password = "betterdb-test-valkey-password";
    };
    betterdb-auth-secret = {
      package = packages.secret;
      aliases = [ "authSecret" ];
      config.stringData.secret = "0123456789abcdef0123456789abcdef";
    };
    betterdb-encryption-key = {
      package = packages.secret;
      aliases = [ "encryptionKey" ];
      config.stringData.key = "0123456789abcdef";
    };
  };
in

kix.buildCluster {
  name = "betterdb";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind

    (
      { ref, ... }:
      let
        # The operator and the server both answer `prometheus`; the monitor
        # kinds come from the operator.
        operator = ref.monitoring.prometheus-operator;
      in
      {
        availablePackages = packages;
        networkPolicy.enable = true;

        # kind runs with the default CNI disabled; the managed cilium
        # instance fills the cni role, as homelab-kind does.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;

        instances.ingress-system.ingress-nginx.package = packages.experimental.ingress-nginx;
        instances.monitoring = {
          prometheus-operator.package = packages.experimental.prometheus-operator;
          prometheus.package = packages.experimental.prometheus;
        };

        # The operator is cluster-wide; one instance serves every namespace.
        instances.stackgres-system.stackgres-operator.package = packages.experimental.stackgres-operator;

        instances.betterdb = secrets // {
          betterdb = {
            package = packages.experimental.betterdb;
            config.ingress.host = "betterdb.localtest.me";
            deps.prometheus = operator;
          };
          valkey = {
            package = packages.valkey;
            deps.prometheus = operator;
          };
          # StackGres and CloudNativePG both answer `postgres`; this optional
          # instance picks StackGres for the database below.
          stackgres-cluster = {
            package = packages.experimental.stackgres-cluster;
            optional = true;
          };
          database.package = packages.experimental.stackgres-database;
          betterdb-admin = {
            package = packages.secret;
            aliases = [ "bootstrapAdmin" ];
            config = {
              source = ./dev-secrets/betterdb-admin.sops.yaml;
              keys = [
                "email"
                "password"
              ];
            };
          };
          # A SOPS source lets stackgres-database render the role's password
          # in the cluster's namespace for its bootstrap Job too.
          database-password = {
            package = packages.secret;
            aliases = [ "password" ];
            config = {
              source = ./dev-secrets/betterdb-db.sops.yaml;
              keys = [ "password" ];
            };
          };
        };

        instances.betterdb-sentinel = secrets // {
          betterdb = {
            package = packages.experimental.betterdb;
            config = {
              storageType = "memory";
              # The Valkey container's default memory limit, 512Mi.
              env.DB_MEMORY_LIMIT_BYTES = "536870912";
              ingress.host = "betterdb-sentinel.localtest.me";
            };
            deps.prometheus = operator;
          };
          betterdb-admin = {
            package = packages.secret;
            aliases = [ "bootstrapAdmin" ];
            config.stringData = {
              email = "owner@betterdb-sentinel.localtest.me";
              password = "betterdb-test-sentinel-owner";
            };
          };
          valkey = {
            package = packages.valkey;
            config.sentinel.enabled = true;
            deps.prometheus = operator;
          };
        };
      }
    )
  ];
}
