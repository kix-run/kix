# Return the network policy intents for the CoreDNS a platform installs in
# `kube-system`, named `<prefix>-coredns-egress` and `<prefix>-coredns-ingress`.
# The `kind`, `k3s`, `rke2`, `kubeadm`, and `talos` flavours declare them,
# because Cilium's `always` mode blocks a pod that no policy allows.
#
# Return no intents when `cluster.roles.dns.binding` is "absent". The platform
# then runs no CoreDNS, and the `coredns` package declares its own rules. Its
# pods carry the same `k8s-app: kube-dns` label, so these intents would select
# them too.
#
# The flavour declares the intents itself rather than on `platform-dns`,
# because `platform-dns` is optional and may stay inactive while CoreDNS runs.

{ lib, config }:
prefix:
let
  dns53 = [
    {
      port = 53;
      protocol = "UDP";
    }
    {
      port = 53;
      protocol = "TCP";
    }
  ];
  coredns = {
    namespace = "kube-system";
    podSelector."k8s-app" = "kube-dns";
  };
in
lib.optionalAttrs (config.cluster.roles.dns.binding != "absent") {
  "${prefix}-coredns-egress" = coredns // {
    egress = [
      { to = "apiserver"; }
      {
        to = "world";
        ports = dns53;
      }
    ];
  };
  # Pods and node resolvers query CoreDNS. The `cluster` entity names the
  # nodes as well as the pods.
  "${prefix}-coredns-ingress" = coredns // {
    ingress = [
      {
        from = "world";
        entities = [ "cluster" ];
        ports = dns53;
      }
    ];
  };
}
