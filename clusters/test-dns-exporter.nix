# clusters/test-dns-exporter.nix: dns-exporter under Cilium default deny,
# asking the cluster's own DNS service.
#
# After the deploy, this prints `dnsexp_dns_query_success` with the value 1:
#   kubectl -n monitoring port-forward svc/dns-exporter 15353 &
#   curl -s 'http://127.0.0.1:15353/query?server=udp://kube-dns.kube-system.svc.cluster.local&query_name=kubernetes.default.svc.cluster.local&family=ipv4' \
#     | grep dnsexp_dns_query_success
#
# Kind:     scripts/kind-for-test.sh dns-exporter

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in
kix.buildCluster {
  name = "test-dns-exporter";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
    {
      # kind runs with the default CNI disabled, so the managed cilium
      # instance fills the cni role.
      cluster.roles.cni = {
        binding = "absent";
        provider = null;
      };
      networkPolicy.enable = true;
      instances.kube-system.cilium.package = packages.experimental.cilium;
      instances.monitoring.dns-exporter.package = packages.experimental.dns-exporter;
    }
  ];
}
