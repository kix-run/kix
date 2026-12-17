# clusters/test-consumers-cilium.nix: a platform cluster under Cilium
# default deny that grants consumer `acme` its web Service.
#
# The grant makes the netpol plugin write the CiliumNetworkPolicy
# `kix-consumer-acme-web` in `platform`. It admits pods from every namespace
# labelled `kix.run/consumer=acme` and from no other namespace. The platform
# does not create the consumer's namespaces, so the check creates two. A
# consumer cluster's own policies would let its pods dial out, so the check
# gives each namespace an egress policy of its own. Under Cilium's `always`
# enforcement mode a namespace without one cannot reach anything.
#
# Kind:   scripts/kind-for-test.sh consumers-cilium
# Check:  kubectl create namespace acme-one
#         kubectl label namespace acme-one kix.run/consumer=acme
#         kubectl create namespace stranger
#         Apply a CiliumNetworkPolicy with `endpointSelector: {}` and
#         `egress: [ { toEntities: [ all ] } ]` in both namespaces, then run
#         in each one:
#         kubectl -n <ns> run curl --rm -i --restart=Never \
#           --image=curlimages/curl -- -sS -m 5 -o /dev/null -w '%{http_code}\n' \
#           http://web.platform.svc.cluster.local:8080
#         acme-one gets 200. stranger times out.

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "consumers-cilium";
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
      networkPolicy = {
        enable = true;
        directions = "both";
      };

      instances.kube-system.cilium.package = packages.experimental.cilium;

      namespaces.platform = { };

      instances.platform.web.package = {
        meta.version = "test";
        build =
          {
            self,
            scope,
            kix,
            ...
          }:
          {
            root = self.svc;
            deployment = scope.mkDeployment {
              name = "web";
              spec = {
                selector.matchLabels = scope.selectorLabels;
                template = {
                  metadata.labels = scope.selectorLabels;
                  spec.containers = [
                    {
                      name = "web";
                      image = "nginxinc/nginx-unprivileged:1.27-alpine";
                      securityContext.runAsNonRoot = true;
                      ports = [ (kix.port "http" 8080) ];
                      resources = {
                        requests = {
                          cpu = "10m";
                          memory = "16Mi";
                        };
                        limits.memory = "64Mi";
                      };
                    }
                  ];
                };
              };
            };
            svc = self.deployment |> kix.service.fromWorkload { name = "web"; } |> scope.mkResource;
          };
      };

      consumers.acme = {
        namespaces."acme-*" = {
          podSecurity = "baseline";
          max = 5;
        };
        services = [ "platform/web" ];
      };
    }
  ];
}
