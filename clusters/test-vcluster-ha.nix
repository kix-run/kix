# clusters/test-vcluster-ha.nix: one vCluster virtual cluster, `env-a`, at
# availability `node` on a kind cluster with three workers, under Cilium
# default deny. The control plane is three replicas of a Deployment on three
# etcd members the package deploys.
#
# Build:  kix build vcluster-ha
# Kind:   scripts/kind-for-test.sh vcluster-ha
#         The kubeconfig and port-forward steps are those of
#         clusters/test-vcluster.nix.

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "test-vcluster-ha";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
    {
      availablePackages = packages;
      networkPolicy.enable = true;
      cluster.capabilities.multiNode = true;

      cluster.roles.cni = {
        binding = "absent";
        provider = null;
      };
      instances.kube-system.cilium.package = packages.experimental.cilium;

      instances.vc-env-a.env-a = {
        package = packages.experimental.vcluster;
        availability = "node";
        config.store = "etcd";
      };
    }
  ];
}
