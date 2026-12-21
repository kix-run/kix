# kind flavor for local development and CI.
#
# Stock kind installs `kindnet` CNI (exclusive), CoreDNS, and an ephemeral
# default StorageClass named `standard` (`local-path-provisioner`), with no
# LoadBalancer controller. When kind is created with `disableDefaultCNI = true`,
# set `cluster.roles.cni.binding = "absent"` to deploy a managed CNI such as
# Cilium.
#
# When `networkPolicy.enable = true`, this flavor declares platform network
# policy intents for CoreDNS and `local-path-provisioner` so Cilium's `always`
# enforcement mode does not block system pods.

{
  lib,
  kix,
  config,
  ...
}:
let
  platformDns = import ./platform-dns.nix {
    inherit lib kix;
    inherit (config) clusterDomain;
  };
  platformStorage = import ./platform-storage.nix { inherit kix; };
  corednsIntents = import ./coredns-intents.nix { inherit lib config; };
in
{
  cluster.provider = lib.mkDefault "kind";

  # Default `networking.podSubnet` in kind.
  cluster.network.podCidr = lib.mkDefault "10.244.0.0/16";

  cluster.roles = {
    cni = {
      binding = lib.mkDefault "exclusive";
      provider = lib.mkDefault "kindnet";
    };
    # Override to "absent" when the kind config skips the kubeadm phase
    # `addon/coredns`.
    dns.binding = lib.mkDefault "shadowable";
    storageClasses.binding = lib.mkDefault "shadowable";
    loadBalancer.binding = lib.mkDefault "absent";
    snapshotController.binding = lib.mkDefault "absent";
    gatewayApi.binding = lib.mkDefault "absent";
    metricsApi.binding = lib.mkDefault "absent";
    registryMirror.binding = lib.mkDefault "absent";
  };

  # The kind node image enables `discard_unpacked_layers` in the v2 containerd
  # config table `[plugins."io.containerd.grpc.v1.cri".containerd]`. Set this
  # to false when `containerdConfigPatches` disables `discard_unpacked_layers`
  # in that same table.
  cluster.containerd.discardUnpackedLayers = lib.mkDefault true;

  cluster.capabilities = {
    multiNode = lib.mkDefault false;
    availabilityZones = lib.mkDefault [ ];
    managedControlPlane = lib.mkDefault false;
    nodeAutoscaling = lib.mkDefault false;
    privilegedContainers = lib.mkDefault true;
    daemonSets = lib.mkDefault true;
  };

  instances.kube-system = {
    platform-dns = platformDns {
      name = "kube-dns";
      namespace = "kube-system";
      optional = false;
    };

    # Backed by the kind node container filesystem. Volumes do not survive
    # node container restarts.
    platform-storage = platformStorage "standard";
  };

  # CoreDNS reaches the API server and upstream resolvers, and answers pods
  # and nodes. `local-path-provisioner` pods in `local-path-storage` reach the
  # API server and DNS.
  networkPolicy.platformIntents = lib.mkIf config.networkPolicy.enable (
    corednsIntents "kind"
    // {
      local-path-provisioner-egress = {
        scope = "clusterwide";
        targetNamespace = "local-path-storage";
        podSelector = {
          "app" = "local-path-provisioner";
        };
        egress = [
          { to = "apiserver"; }
          { to = "dns"; }
        ];
      };
    }
  );
}
