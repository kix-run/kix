# clusters/test-vcluster.nix: one vCluster virtual cluster, `env-a`, in the
# namespace `vc-env-a`, under Cilium default deny.
#
# The sync options are on: the host's StorageClasses and nodes are shown
# inside, and the cluster's own CoreDNS Service is replicated into the
# virtual cluster as `default/host-dns`. kind offers availability
# `none`, so the control plane is one replica on SQLite. The three-replica
# control plane on etcd is `clusters/test-vcluster-ha.nix`.
#
# Build:  kix build vcluster
# Kind:   scripts/kind-for-test.sh vcluster
#         Then read the kubeconfig vCluster writes into `vc-env-a`, forward
#         the Service, and use the virtual cluster:
#           kubectl -n vc-env-a get secret vc-env-a -o jsonpath='{.data.config}' | base64 -d > vc.kubeconfig
#           kubectl -n vc-env-a port-forward svc/env-a 18443:443
#           kubectl --kubeconfig vc.kubeconfig --server https://localhost:18443 \
#             --tls-server-name env-a.vc-env-a.svc.cluster.local get ns

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "test-vcluster";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
    {
      availablePackages = packages;
      networkPolicy.enable = true;

      # kind runs with the default CNI disabled, so the managed cilium
      # instance fills the cni role.
      cluster.roles.cni = {
        binding = "absent";
        provider = null;
      };
      instances.kube-system.cilium.package = packages.experimental.cilium;

      instances.vc-env-a.env-a = {
        package = packages.experimental.vcluster;
        config = {
          syncNodes.enabled = true;
          replicateServices.fromHost = [
            {
              from = "kube-system/kube-dns";
              to = "default/host-dns";
            }
          ];
        };
      };
    }
  ];
}
