# clusters/test-log-agents.nix: the two packages that run the Vector agent,
# clickhouse-logs and loki-logs, each beside the smallest backend it can
# write to, under Cilium's default-deny policies.
#
# Both packages share clickhouse-logs/vector-agent.nix, so a Vector upgrade
# is tested here against both backends at once. Each package's health check
# is on, so a deploy proves that every agent delivered to its backend.
#
# loki-logs also ships the nodes' login events and the API server's audit
# log. The kind data turns on audit logging: a kubeadm patch gives
# kube-apiserver a policy that logs every request's metadata and a log
# file under /var/log/kubernetes/audit, rotated at 1 MB with three files
# kept, so a deploy sees the agent follow rotations. An extra mount brings
# the policy file (clusters/test-log-agents.audit-policy.yaml) into the
# control-plane node. kind nodes run systemd and keep the journal in
# /run/log/journal. prometheus-operator renders the ServiceMonitors and the
# loki-logs alert rules, which test-log-agents.rules-test.yaml tests. To
# see both streams arrive, write an auth entry on a node and query Loki:
#
#   docker exec kix-log-agents-worker logger -p authpriv.notice kix-host-auth-test
#   kubectl -n lokilogs port-forward svc/loki 3100 &
#   curl -sG localhost:3100/loki/api/v1/query_range \
#     --data-urlencode 'query={job=~"host-auth|k8s-audit"}' --data-urlencode limit=5
#
# Kind:    scripts/kind-for-test.sh log-agents
#
{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "test-log-agents";
  modules = [
    (approvals.vectorAgent {
      namespace = "chlogs";
      name = "logs";
    })
    (approvals.cilium { })
    (approvals.vectorAgent {
      namespace = "lokilogs";
      name = "loki-logs";
    })
    # hostAuth reads the journal. kind keeps it in /run/log/journal, as a
    # node without persistent journald storage does.
    { instances.lokilogs.loki-logs.approve.hostPath = [ "/run/log/journal" ]; }
    kix.flavors.kind

    (
      { ref, ... }:
      {
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        networkPolicy.enable = true;

        instances.kube-system.cilium.package = packages.experimental.cilium;
        # Renders the ServiceMonitors and the alert rules, which
        # test-log-agents.rules-test.yaml tests.
        instances.monitoring.prometheus-operator.package = packages.experimental.prometheus-operator;

        instances.analytics = {
          clickhouse = {
            package = packages.experimental.clickhouse;
            config.resources.requests.cpu = "250m";
          };
          clickhouse-data = {
            package = packages.persistent-volume-claim;
            aliases = [ "storage" ];
            config.size = "2Gi";
          };
          clickhouse-credentials = {
            package = packages.secret;
            aliases = [ "credentials" ];
            config.stringData.password = "clickhouse-dev-password";
          };
        };

        instances.chlogs = {
          logs = {
            package = packages.experimental.clickhouse-logs;
            config = {
              healthCheck.enabled = true;
              retentionDays = 3;
            };
          };
          logs-db = {
            package = packages.experimental.clickhouse-database;
            deps.clickhouse = ref.analytics.clickhouse;
            config = {
              database = "logs";
              user = "logs_writer";
              privileges = [ "INSERT" ];
            };
          };
          logs-db-password = {
            package = packages.secret;
            aliases = [ "password" ];
            config = {
              source = ./dev-secrets/clickhouse-logs-writer.sops.yaml;
              keys = [ "password" ];
            };
          };
        };

        instances.lokilogs = {
          loki = {
            package = packages.experimental.loki;
            # kind's local-path claims live on the host's disk, so Loki
            # measures the host's usage and refuses every push once a busy
            # development machine passes the 90% default. 0 turns the check off.
            config.settings.ingester.wal.disk_full_threshold = 0;
          };
          loki-data = {
            package = packages.persistent-volume-claim;
            aliases = [ "storage" ];
            config.size = "1Gi";
          };
          loki-logs = {
            package = packages.experimental.loki-logs;
            config = {
              healthCheck.enabled = true;
              # kind nodes keep the journal in memory only.
              hostAuth = {
                enabled = true;
                journalDirectory = "/run/log/journal";
              };
              apiServerAudit = {
                enabled = true;
                # Where the kind data's kubeadm patch points kube-apiserver.
                path = "/var/log/kubernetes/audit/audit.log";
              };
            };
          };
        };
      }
    )
  ];
}
