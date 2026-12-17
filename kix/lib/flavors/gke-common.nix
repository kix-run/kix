# Return the module that GKE Standard and GKE Autopilot share.
#
# Both run GKE Dataplane V2, `kube-dns` with NodeLocal DNSCache, the GKE
# metrics-server, Workload Identity Federation for GKE, konnectivity, and
# `standard-rwo` as the default StorageClass. Each flavour sets its own
# provider, capabilities, and `loadBalancer` binding, and names the namespace
# that holds its platform imports in `instanceNamespace`.

{ instanceNamespace }:
{
  config,
  lib,
  kix,
  ...
}:
let
  platformDns = import ./platform-dns.nix {
    inherit lib kix;
    inherit (config) clusterDomain;
  };
  platformStorage = import ./platform-storage.nix { inherit kix; };
  platformCloudIdentity = import ./cloud-identity.nix { inherit kix; };
  platformNetworkPolicy = import ./platform-network-policy.nix {
    inherit lib kix;
    inherit (config.cluster) network;
  };
  mechanisms = import ../vocab/cloud-identity-mechanisms.nix { inherit lib; };
in
{
  # The cloud runs and upgrades the pods in kube-system, so Kix writes no
  # default deny there.
  networkPolicy.platformNamespaces = lib.mkDefault [ "kube-system" ];

  cluster.roles = {
    cni = {
      binding = lib.mkDefault "exclusive";
      provider = lib.mkDefault "gke-native (dataplane v2)";
    };
    # Dataplane V2 always enforces the standard NetworkPolicy, and a second
    # enforcer such as Cilium cannot run beside it.
    network-policy-enforcer = {
      binding = lib.mkDefault "exclusive";
      provider = lib.mkDefault "GKE Dataplane V2";
    };
    dns.binding = lib.mkDefault "shadowable";
    storageClasses.binding = lib.mkDefault "shadowable";
    loadBalancer.provider = lib.mkDefault "gcp-network-lb";
    # GKE runs a managed metrics-server in kube-system.
    metricsApi = {
      binding = lib.mkDefault "exclusive";
      provider = lib.mkDefault "metrics-server (gke-managed)";
    };
  };

  # The API server calls admission webhooks and aggregated APIs through the
  # konnectivity-agent pods in kube-system, which a live GKE Standard
  # cluster showed. A private cluster or one without konnectivity is
  # untested.
  cluster.network.apiServer.sources = lib.mkDefault [
    {
      namespace = "kube-system";
      podSelector."k8s-app" = "konnectivity-agent";
    }
  ];

  instances.${instanceNamespace} = {
    platform-dns = platformDns {
      name = "kube-dns";
      namespace = "kube-system";
      peers = import ./gke-dns-peers.nix;
    };

    cloud-identity = platformCloudIdentity { mechanism = mechanisms.gke { }; };

    # How Dataplane V2 matches an ipBlock, each tested on a live GKE cluster:
    # never against pod addresses, against node addresses when the ipBlock
    # covers the node range, and after Service address translation.
    platform-network-policy = platformNetworkPolicy {
      provider = "GKE Dataplane V2";
      ipBlockSelectsPods = false;
      ipBlockSelectsNodes = true;
      ipBlockSeesServiceAddress = false;
      # Google documents that a VPC-native cluster, which Dataplane V2
      # requires, gives nodes the subnet's primary range and pods and
      # Services other ranges. On a live GKE cluster, leaving the node range
      # out of `0.0.0.0/0` kept internet egress working.
      nodeRangeHoldsOnlyNodes = true;
      # The pod range is a secondary range of its own on a VPC-native
      # cluster (documented by Google). An ipBlock never matches pods here,
      # so Kix never needs to leave it out of `world`.
      podRangeHoldsOnlyPods = true;
    };

    platform-storage = platformStorage "standard-rwo";
  };
}
