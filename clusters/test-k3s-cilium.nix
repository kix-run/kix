# clusters/test-k3s-cilium.nix: k3s with Cilium in place of Flannel and
# kube-proxy, ServiceLB in front of an echo server's LoadBalancer Service.
#
# Tests that ServiceLB's pods reach the Service they forward to. Each
# ServiceLB pod rewrites the packets it receives to the Service's cluster IP
# inside its own network namespace. The k3s flavour sets
# cluster.network.loadBalancerForwardsFromPods, so the cilium instance turns
# off socket-level load balancing inside pods and translates those packets.
#
# k3s starts without Flannel, its network policy controller, kube-proxy, and
# Traefik (clusters/test-k3s-cilium.k3s.json). metrics-server stays, so the
# first deploy also checks that Kix installs the CNI while the
# metrics-server API cannot answer.
#
# Cilium values:
#   - k8sServiceHost: Cilium replaces kube-proxy, so it cannot reach the API
#     server through the `kubernetes` Service. Every k3s node runs a local
#     load balancer to the API servers on 127.0.0.1:6444.
#   - cgroup: k3d nodes are Docker containers with their own cgroup
#     namespace. A cgroup2 file system that Cilium mounts covers only its own
#     pod, so socket-level load balancing would miss every other pod. The
#     node's /sys/fs/cgroup covers the whole node.
#
# Build:  kix build k3s-cilium
# k3s:    scripts/k3s-cilium.sh

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "k3s-cilium";
  modules = [
    (approvals.cilium { cgroupRoot = "/sys/fs/cgroup"; })
    kix.flavors.k3s

    {
      cluster.roles.cni.binding = "absent";
      cluster.capabilities.multiNode = true;

      instances.kube-system.cilium = {
        package = packages.experimental.cilium;
        config.values = {
          kubeProxyReplacement = true;
          k8sServiceHost = "127.0.0.1";
          k8sServicePort = 6444;
          cgroup = {
            autoMount.enabled = false;
            hostRoot = "/sys/fs/cgroup";
          };
        };
      };

      instances.echo.echo-server = {
        package = packages.echo-server;
        config = {
          message = "hello from k3s";
          service.type = "LoadBalancer";
        };
      };
    }
  ];
}
