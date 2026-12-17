# clusters/test-node-exporter.nix: node-exporter on every node of a kind
# cluster, scraped by Prometheus under Cilium default deny.
#
# The monitoring module brings prometheus-operator and Prometheus, and
# node-exporter with its ServiceMonitor, the textfile collector, and the
# host filesystem alerts. Alertmanager, Grafana, kube-state-metrics, and the
# default rules are off, so Prometheus scrapes node-exporter and itself. A
# working deploy shows a node-exporter target per node as up in
# Prometheus's `/api/v1/targets`, and `node_textfile_*` series for a file
# written to /var/lib/node_exporter/textfile_collector on a node.
#
# Kind:     scripts/kind-for-test.sh node-exporter

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "node-exporter";
  specialArgs = { inherit packages kix; };
  modules = [
    (approvals.cilium { })
    (approvals.node-exporter {
      namespace = "monitoring-system";
      name = "node-exporter";
    })
    kix.flavors.kind
    kix.modules.experimental.monitoring

    {
      cluster.availability.default = "none";
      cluster.capabilities.multiNode = true;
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
        alertmanager.enabled = false;
        grafana.enabled = false;
        kubeStateMetrics.enabled = false;
        defaultRules.enabled = false;
      };
    }
  ];
}
