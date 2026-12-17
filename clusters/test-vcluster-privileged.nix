# clusters/test-vcluster-privileged.nix: one vCluster virtual cluster,
# `env-a`, whose tenants may run privileged pods on the host's nodes, such as
# node agents. The cluster approves it on the instance with
# `approve.createdPods.privileged`, and the host namespace `vc-env-a` then
# enforces `privileged`.
#
# Build:  kix build vcluster-privileged
# Kind:   scripts/kind-for-test.sh vcluster-privileged
#         Then, with the virtual cluster's kubeconfig (see
#         clusters/test-vcluster.nix), start a privileged pod inside and
#         find its copy in host namespace `vc-env-a`:
#           kubectl --kubeconfig vc.kubeconfig --server https://localhost:18443 \
#             --tls-server-name env-a.vc-env-a.svc.cluster.local \
#             run agent --image=busybox --restart=Never \
#             --overrides='{"spec":{"hostPID":true,"containers":[{"name":"agent","image":"busybox","command":["sleep","3600"],"securityContext":{"privileged":true}}]}}'
#         The port-forward drops after each `kubectl exec` through it; start it
#         again before the next command.

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "test-vcluster-privileged";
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
          podSecurity = "privileged";
          syncNodes.enabled = true;
        };
        approve.createdPods.privileged = true;
      };
    }
  ];
}
