# clusters/test-consumers-cilium.nix: a platform cluster under Cilium
# default deny that grants consumer `acme` its web Service, and keeps the
# consumer's pods from loosening their own namespace.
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
#
# The platform also stops a consumer's own pods from loosening their
# namespace. In the same kind cluster:
#
# Check:  kubectl -n acme-one create quota limits --hard=pods=2
#         kubectl -n acme-one create rolebinding all \
#           --clusterrole=cluster-admin --serviceaccount=acme-one:default
#         pod="--as=system:serviceaccount:acme-one:default"
#         Kubernetes refuses each of these, and names `consumers-cilium`:
#         kubectl $pod label ns acme-one pod-security.kubernetes.io/enforce=privileged
#         kubectl $pod label ns acme-one kix.run/consumer-
#         kubectl $pod label ns acme-one kix.run/consumer=other --overwrite
#         kubectl $pod patch ns acme-one --subresource=status --type merge \
#           -p '{"metadata":{"labels":{"pod-security.kubernetes.io/enforce":"privileged"}}}'
#         kubectl $pod -n acme-one patch quota limits --type merge \
#           -p '{"spec":{"hard":{"pods":"99"}}}'
#         kubectl $pod -n acme-one delete quota limits
#         These still work:
#         kubectl $pod -n acme-one create configmap own --from-literal=a=b
#         kubectl -n acme-one patch quota limits --type merge \
#           -p '{"spec":{"hard":{"pods":"3"}}}'
#         So does a patch from an account that may patch in the whole
#         cluster but not update, as a deploy account can be:
#         kubectl create serviceaccount deployer
#         kubectl create clusterrole patcher --verb=get,patch --resource=resourcequotas
#         kubectl create clusterrolebinding patcher --clusterrole=patcher \
#           --serviceaccount=default:deployer
#         kubectl --as=system:serviceaccount:default:deployer -n acme-one \
#           patch quota limits --type merge -p '{"spec":{"hard":{"pods":"4"}}}'
#         And the namespace can be deleted:
#         kubectl delete namespace acme-one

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
