# clusters/test-cdi-upgrade.nix: CDI under Cilium default-deny on a one-node
# kind cluster, for testing a CDI version change.
#
# A `disks` package builds two DataVolumes the upgrade must keep:
#   - `scratch`, a blank disk;
#   - `cirros`, a disk imported from a registry image through an importer
#     pod, which the policy from cdi.out.mkImporterPolicy admits.
# The deploy finishes once both are Succeeded. The upgrade test deploys the
# old package, deploys the new one over it, checks that the CDI resource
# reports the new version in `status.observedVersion` and that every operand
# pod runs the new images, that both DataVolumes and their claims survive,
# and that a new import still completes. It needs no /dev/kvm.
#
# Bring up: kind create cluster --name <name> --kubeconfig <file> --config <config>
#           where the config sets networking.disableDefaultCNI = true
# Deploy:   kix deploy cdi-upgrade --context kind-<name> -y

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

let
  disksPackage =
    { scope, ... }:
    {
      meta = {
        description = "DataVolumes that a CDI upgrade must keep";
        owner = "platform";
      };
      build =
        { self, cdi, ... }:
        {
          scratch = cdi.out.mkDataVolume scope {
            name = "scratch";
            spec = {
              source.blank = { };
              storage = {
                accessModes = [ "ReadWriteOnce" ];
                resources.requests.storage = "64Mi";
              };
            };
          };

          cirros = cdi.out.mkDataVolume scope {
            name = "cirros";
            spec = {
              source.registry = {
                # The importer refuses a reference with both a tag and a
                # digest, so the image is named by digest alone (the v1.5.0
                # tag).
                url = "docker://quay.io/kubevirt/cirros-container-disk-demo@sha256:b3173a795eddc0c8f6923bb197928b7c0876aade4daf85d0558dfae65f403fe2";
                pullMethod = "pod";
              };
              storage = {
                accessModes = [ "ReadWriteOnce" ];
                resources.requests.storage = "1Gi";
              };
            };
          };

          # The importer pulls the image from quay.io and its CDN.
          importer = cdi.out.mkImporterPolicy scope {
            operandOf = self.cirros;
            egress = [
              {
                to = "world";
                ports = [
                  {
                    port = 443;
                    protocol = "TCP";
                  }
                ];
              }
            ];
          };

          root = {
            resource = self.cirros;
            requires = [ self.scratch ] ++ builtins.filter (p: p != null) [ self.importer ];
          };
        };
    };
in
kix.buildCluster {
  name = "cdi-upgrade";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind

    {
      cluster.availability.default = "none";
      # kind runs with disableDefaultCNI, so the managed cilium instance
      # fills the vacant CNI role.
      cluster.roles.cni = {
        binding = "absent";
        provider = null;
      };
      networkPolicy.enable = true;

      namespaces = {
        cdi = { };
        disks = { };
      };

      instances = {
        kube-system.cilium.package = packages.experimental.cilium;
        cdi.cdi.package = packages.experimental.cdi;
        disks.disks.package = disksPackage;
      };
    }
  ];
}
