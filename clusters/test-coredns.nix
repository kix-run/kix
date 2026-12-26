# clusters/test-coredns.nix: coredns as the only DNS server of a kind
# cluster, under Cilium default-deny, with its ServiceMonitor and alerts.
#
# The kind cluster skips kubeadm's CoreDNS addon, so the instance below is
# the server every pod's resolv.conf names. It takes the kubelet's
# clusterDNS address, 10.96.0.10, and the Service name kube-dns. The kind
# flavour's platform-dns import is optional here, so no deploy waits for
# kind's own CoreDNS. The instance runs two replicas at availability `pod`,
# and a second server block answers `kix.test` from the `hosts` plugin, so
# a query for it shows that the Corefile the package renders is the one
# CoreDNS serves.
#
# `dns-probe/resolver` is a workload in a default-deny namespace whose
# readiness probe resolves probe.kix.test. It has no ordering edge on the
# CoreDNS policies, so it becoming Ready on the first deploy shows that the
# DNS egress every pod gets is enough.
#
# The kind data skips kubeadm's addon/coredns phase.
#
# Build:  kix build coredns
# Kind:   scripts/kind-for-test.sh coredns
# Check:  kubectl run dig --rm -i --restart=Never --image=busybox -- \
#           nslookup kubernetes.default

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "coredns";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind

    {
      cluster.capabilities.multiNode = true;

      # kind runs with the default CNI disabled; the managed cilium instance
      # fills the vacant role.
      cluster.roles.cni = {
        binding = "absent";
        provider = null;
      };
      # kind skips its CoreDNS, so the flavour declares no network policy for
      # it. The instance runs on the policies its own package declares.
      cluster.roles.dns.binding = "absent";
      networkPolicy.enable = true;

      namespaces.monitoring = { };
      namespaces.dns-probe = { };

      instances = {
        kube-system = {
          cilium = {
            package = packages.experimental.cilium;
            config.values = {
              kubeProxyReplacement = false;
              prometheus.enabled = false;
              ipam.operator.clusterPoolIPv4PodCIDRList = [ "10.244.0.0/16" ];
            };
          };

          kube-dns = {
            package = packages.experimental.coredns;
            availability = "pod";
            config = {
              clusterIP = "10.96.0.10";
              metrics.enabled = true;
              servers.kix-test = {
                zones = [ "kix.test" ];
                plugins = {
                  errors = { };
                  hosts.block = [
                    "192.0.2.10 probe.kix.test"
                    "fallthrough"
                  ];
                };
              };
            };
          };

          # The kind flavour imports the `kube-system/kube-dns` Service here,
          # and the deploy waits for it to have a ready endpoint.
          platform-dns.optional = true;
        };

        monitoring.prometheus-operator.package = packages.experimental.prometheus-operator;

        # Ready only while the pod can resolve a name. The namespace is
        # default deny, and the pod has no dependency, so its only way out
        # is the DNS egress every pod gets.
        dns-probe.resolver.package = {
          meta.version = "test";
          build =
            { self, scope, ... }:
            {
              root = self.deployment;
              deployment = scope.mkDeployment {
                name = "resolver";
                spec = {
                  selector.matchLabels = scope.selectorLabels;
                  template = {
                    metadata.labels = scope.selectorLabels;
                    spec.containers = [
                      {
                        name = "resolver";
                        image = "busybox:1.36";
                        command = [
                          "sleep"
                          "infinity"
                        ];
                        readinessProbe = {
                          exec.command = [
                            "nslookup"
                            "probe.kix.test"
                          ];
                          periodSeconds = 5;
                          timeoutSeconds = 5;
                        };
                        securityContext = {
                          runAsNonRoot = true;
                          runAsUser = 65534;
                          readOnlyRootFilesystem = true;
                          allowPrivilegeEscalation = false;
                          capabilities.drop = [ "ALL" ];
                        };
                        resources = {
                          requests = {
                            cpu = "5m";
                            memory = "8Mi";
                          };
                          limits.memory = "16Mi";
                        };
                      }
                    ];
                  };
                };
              };
            };
        };
      };
    }
  ];
}
