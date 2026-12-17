# homelab-k3s: the full homelab service set on k3s, with Cilium in place of
# Flannel under network policy, and ServiceLB in front of ingress-nginx.
#
# k3s starts without Flannel and its network policy controller
# (cluster-k3s.k3s.json), and keeps its other bundled components: Traefik,
# metrics-server, ServiceLB, and kube-proxy. Cilium keeps its default of no
# kube-proxy replacement. The cgroup values are for k3s in Docker
# (clusters/test-k3s-cilium.nix explains them).
#
# k3s:    scripts/k3s-for-test.sh homelab-k3s

{ kix, packages }:

kix.buildCluster {
  specialArgs = { inherit packages kix; };
  modules = [
    ((import ../approvals.nix).cilium { cgroupRoot = "/sys/fs/cgroup"; })
    kix.flavors.k3s
    ./base.nix

    (
      { lib, ... }:
      {
        cluster.roles.cni.binding = "absent";
        cluster.capabilities.multiNode = false;
        networkPolicy.enable = true;

        instances.kube-system.cilium = {
          package = packages.experimental.cilium;
          config.values.cgroup = {
            autoMount.enabled = false;
            hostRoot = "/sys/fs/cgroup";
          };
        };

        monitoring.loki.storageSize = lib.mkDefault "5Gi";
        instances.monitoring-system.loki-logs.config.healthCheck.enabled = true;

        instances.ingress-nginx.ingress-nginx = {
          package = packages.experimental."ingress-nginx";
        };
      }
    )
  ];
}
