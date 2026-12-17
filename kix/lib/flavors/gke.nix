# GKE Standard flavor.
#
# GKE Standard provides a managed control plane, GKE Dataplane V2 (exclusive
# `cni` role), `kube-dns`, GCP Network Load Balancer, and the PD CSI driver
# with `standard-rwo` as the default StorageClass.
#
# Dataplane V2 always enforces standard Kubernetes NetworkPolicy and does not
# serve CiliumNetworkPolicy. The `platform-network-policy` import claims the
# `network-policy-enforcer` role, so generated policy is written as
# NetworkPolicy objects.
#
# Pods get Google Cloud identities through Workload Identity Federation for
# GKE, which the `cloud-identity` import declares.
#
# GKE enables NodeLocal DNSCache by default from version 1.34.1, so pods send
# DNS queries to a cache on their own node. The `platform-dns` import lists
# that cache among the DNS peers (`gke-dns-peers.nix`).
#
# Kix does not model these GKE features, so the flavor does not declare them:
# - Google Cloud Managed Service for Prometheus. It reads its own
#   `monitoring.googleapis.com` resources, not ServiceMonitor or
#   PrometheusRule.
# - The Service range. Since GKE 1.27 it defaults to a range that Google
#   owns, which is not a private RFC 1918 range.

{ lib, ... }:
{
  imports = [ (import ./gke-common.nix { instanceNamespace = "kube-system"; }) ];

  cluster.provider = lib.mkDefault "gke";
  cluster.roles.loadBalancer.binding = lib.mkDefault "shadowable";

  # GKE nodes enable `discard_unpacked_layers` by default. Clusters that apply
  # a node startup script for Spegel set `discardUnpackedLayers = false`.
  # A default GKE node sets no registry `config_path` and has no
  # `/etc/containerd/hosts.d`, so containerd reads mirrors from this path only
  # when such a script or GKE's containerd configuration sets it.
  cluster.containerd = {
    registryConfigPath = lib.mkDefault "/etc/containerd/hosts.d";
    discardUnpackedLayers = lib.mkDefault true;
  };

  cluster.capabilities = {
    # A new GKE node pool has three nodes in each zone.
    multiNode = lib.mkDefault true;
    managedControlPlane = lib.mkDefault true;
    nodeAutoscaling = lib.mkDefault false; # available per node pool, off by default
    daemonSets = lib.mkDefault true;
    gpu = lib.mkDefault false; # requires a GPU node pool
    privilegedContainers = lib.mkDefault true;
    podSecurityEnforcement = lib.mkDefault null;
    # GKE creates the ResourceQuota `gcp-critical-pods` for these classes in
    # `kube-system`, and its quota admission refuses them where no such
    # quota exists.
    criticalPriorityNamespaces = lib.mkDefault [ "kube-system" ];
  };

  cluster.network = {
    podCidr = lib.mkDefault null;
    serviceCidr = lib.mkDefault null;
  };
}
