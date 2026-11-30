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
# Bring up: kind create cluster --name kix-node-exporter --config <config>
#           where the config sets networking.disableDefaultCNI = true and
#           adds one worker beside the control plane
# Deploy:   kix deploy node-exporter --context kind-kix-node-exporter -y

{ kix, packages }:

kix.buildCluster {
  name = "node-exporter";
  specialArgs = { inherit packages kix; };
  modules = [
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
