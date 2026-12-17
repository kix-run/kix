# clusters/test-monitoring-netpol.nix: Prometheus scrapes under default deny.
#
# The smallest kind cluster that exercises the scrape policies of the netpol
# plugin (kix/lib/plugins/netpol/scrape.nix): the monitoring module's
# Prometheus, Alertmanager, kube-state-metrics, node-exporter (on the host
# network), and the default rules in `monitoring-system`, reloader in `reloader`, and a one-instance
# StackGres cluster in `data`, whose PodMonitor scrapes the exporter sidecar
# of operator-created pods on port 9187 (`portNumber`). Cilium is
# installed by Kix with `networkPolicy.enable`. Every target in Prometheus's
# `/api/v1/targets` should be up, Alertmanager should be discovered, and the
# kube-state-metrics rules of the default rules should evaluate with no error.
#
# Kind:     scripts/kind-for-test.sh monitoring-netpol

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "monitoring-netpol";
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
      # kind runs with disableDefaultCNI, so the managed cilium instance
      # fills the vacant CNI role.
      cluster.roles.cni = {
        binding = "absent";
        provider = null;
      };
      networkPolicy.enable = true;
      instances.kube-system.cilium.package = packages.experimental.cilium;

      monitoring.enabled = true;
      monitoring.grafana.enabled = false;
      monitoring.defaultRules.enabled = true;

      instances.reloader.reloader.package = packages.experimental.reloader;

      instances.stackgres-system.stackgres-operator.package = packages.experimental.stackgres-operator;
      instances.data.pg = {
        package = packages.experimental.stackgres-cluster;
        # One instance. A kind cluster runs at availability `none`, where
        # this is also the package's default.
        config.instances = 1;
      };
    }
  ];
}
