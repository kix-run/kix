# clusters/test-grafana-upgrade.nix: Grafana with Prometheus, Alertmanager,
# and Loki under Cilium default-deny, for testing a Grafana version change.
#
# Grafana keeps its SQLite database on a claim, so a deploy of a new Grafana
# version runs its database migrations over data the old version wrote.
# Prometheus, Alertmanager, and Loki are wired as datasources, so a request
# through each one shows that Grafana still loads their plugins. Check
# Prometheus and Loki with `/api/datasources/uid/<uid>/health`. The
# Alertmanager datasource has no backend plugin, so its health endpoint
# always answers 500 `plugin.unavailable`. Check it through the proxy
# instead: `/api/datasources/proxy/uid/alertmanager/api/v2/status`. The node
# exporter and kube-state-metrics are off to keep the cluster small.
#
# Kind:     scripts/kind-for-test.sh grafana-upgrade

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "grafana-upgrade";
  specialArgs = { inherit packages kix; };
  modules = [
    (approvals.cilium { })
    (approvals.vectorAgent {
      namespace = "monitoring-system";
      name = "loki-logs";
    })
    kix.flavors.kind
    kix.modules.experimental.monitoring

    {
      cluster.availability.default = "none";
      # kind runs with disableDefaultCNI, so the managed cilium instance
      # fills the vacant CNI role.
      cluster.roles.cni = {
        binding = "absent";
        provider = null;
      };
      networkPolicy.enable = true;
      instances.kube-system.cilium.package = packages.experimental.cilium;

      monitoring = {
        enabled = true;
        nodeExporter.enabled = false;
        kubeStateMetrics.enabled = false;
        loki.enabled = true;
        grafana.persistence.size = "1Gi";
      };

      scorecard.exceptions = [
        {
          rule = "security.nonRoot";
          instance = "monitoring-system/grafana";
          container = "init-chown-data";
          accept = true;
          reason = "This test runs the container that hands the data volume to the program's user.";
        }
      ];
      # Off by default. On, so that an upgrade test also covers its image.
      instances.monitoring-system.grafana.config.initChownData.enabled = true;

      # Test values only.
      instances.monitoring-system.grafana-admin = {
        package = packages.secret;
        aliases = [ "grafanaAdmin" ];
        config.stringData = {
          admin-user = "admin";
          admin-password = "test-only";
        };
      };
    }
  ];
}
