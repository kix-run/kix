# clusters/test-prometheus-operator-ref.nix: packages that are scraped through
# a VictoriaMetrics operator they reach by reference.
#
# The VictoriaMetrics operator, a VMAgent, and a small VMCluster stand for the
# monitoring that something else installs. `external` refers to that operator
# and answers `prometheus` for kube-state-metrics, which is scraped through
# `kix.monitor`, and for `pods`, whose PodMonitor has a relabeling. After the
# deploy the build holds a VMServiceScrape, a VMPodScrape, and no
# ServiceMonitor or PodMonitor, both report `operational`, and vmselect answers
# `up{job="kube-state-metrics"}` and `up{through="reference"}` with 1.
#
# Kind:     scripts/kind-for-test.sh prometheus-operator-ref

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  # Scrapes the pods of kube-state-metrics a second time, through a
  # PodMonitor with a field that VictoriaMetrics spells differently.
  podScrape = {
    meta.version = "test";
    build =
      {
        self,
        scope,
        prometheus,
        kubeStateMetrics,
        ...
      }:
      {
        monitor = prometheus.out.mkPodMonitor scope {
          name = "pods";
          spec = {
            selector.matchLabels."app.kubernetes.io/name" = kubeStateMetrics.out.name;
            podMetricsEndpoints = [
              {
                port = "telemetry";
                relabelings = [
                  {
                    targetLabel = "through";
                    replacement = "reference";
                  }
                ];
              }
            ];
          };
        };
        root = self.monitor;
      };
  };
in
kix.buildCluster {
  name = "test-prometheus-operator-ref";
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

        instances.monitoring = {
          vm-operator = {
            package = packages.victoria-metrics-operator;
            # `external` answers `prometheus`.
            aliases = [ "vmOperator" ];
          };
          vm-cluster.package = packages.victoria-metrics-cluster;
          vm-agent.package = packages.victoria-metrics-agent;
        };

        instances.app = {
          external = {
            package = packages.experimental.prometheus-operator-ref;
            config.kinds = "victoria-metrics";
          };
          kube-state-metrics.package = packages.kube-state-metrics;
          pods.package = podScrape;
        };
      }
    )
  ];
}
