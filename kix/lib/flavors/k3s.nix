# k3s flavor.
#
# k3s bundles Flannel CNI, CoreDNS, the `local-path` StorageClass, ServiceLB,
# and metrics-server. It also runs an embedded network policy controller
# (kube-router) that enforces standard NetworkPolicy unless k3s starts with
# `--disable-network-policy`. The flavor declares no `network-policy-enforcer`,
# so `networkPolicy.enable = true` needs a Cilium instance. To replace Flannel
# with Cilium, start k3s with `--flannel-backend=none --disable-network-policy`
# and set `cluster.roles.cni.binding = "absent"`. k3s leaves the controller's
# iptables rules on each node after `--disable-network-policy` is added, so
# remove them as the k3s networking docs describe, or reboot the nodes. If k3s
# is started with `--disable local-storage`, override
# `cluster.roles.storageClasses.binding`. If k3s is started with
# `--disable servicelb`, set `cluster.roles.loadBalancer.binding` to match
# what replaces ServiceLB, or set
# `cluster.network.loadBalancerForwardsFromPods = false`. If k3s is started
# with `--disable coredns`, set `cluster.roles.dns.binding = "absent"`.
#
# When `networkPolicy.enable = true`, this flavor declares platform network
# policy intents for the components k3s installs in `kube-system`, so
# default-deny policies there do not block them.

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

  intents = import ./k3s-family-intents.nix { inherit lib; };
  corednsIntents = import ./coredns-intents.nix { inherit lib config; };
  inherit (intents) apiserver inKubeSystem;
  platformStorage = import ./platform-storage.nix { inherit kix; };
in
{
  cluster.provider = lib.mkDefault "k3s";

  # Default `--cluster-cidr` in k3s.
  cluster.network.podCidr = lib.mkDefault "10.42.0.0/16";

  # ServiceLB's svclb pods rewrite traffic from a host port to the
  # Service's cluster IP with iptables in their own network namespace. The
  # fact holds while the flavour's ServiceLB owns the `loadBalancer` role.
  cluster.network.loadBalancerForwardsFromPods = lib.mkDefault (
    config.cluster.roles.loadBalancer.binding == "exclusive"
  );

  cluster.roles = {
    cni = {
      binding = lib.mkDefault "exclusive";
      provider = lib.mkDefault "flannel";
    };
    dns.binding = lib.mkDefault "shadowable";
    storageClasses.binding = lib.mkDefault "shadowable";
    loadBalancer = {
      binding = lib.mkDefault "exclusive";
      provider = lib.mkDefault "servicelb (klipper)";
    };
    # Override to "absent" when k3s is started with `--disable=metrics-server`.
    metricsApi = {
      binding = lib.mkDefault "exclusive";
      provider = lib.mkDefault "metrics-server (k3s packaged component)";
    };
    # Leave `registryMirror` unset by default because k3s only enables its
    # embedded Spegel mirror when `embedded-registry: true` is configured.
  };

  # k3s manages its own containerd under `/var/lib/rancher/k3s/agent`, leaves
  # `discard_unpacked_layers` false, and preserves external `hosts.toml` files
  # across restarts.
  cluster.containerd = {
    socket = lib.mkDefault "/run/k3s/containerd/containerd.sock";
    registryConfigPath = lib.mkDefault "/var/lib/rancher/k3s/agent/etc/containerd/certs.d";
    contentPath = lib.mkDefault "/var/lib/rancher/k3s/agent/containerd/io.containerd.content.v1.content";
    discardUnpackedLayers = lib.mkDefault false;
  };

  cluster.capabilities = {
    managedControlPlane = lib.mkDefault false;
    nodeAutoscaling = lib.mkDefault false;
    privilegedContainers = lib.mkDefault true;
    daemonSets = lib.mkDefault true;
  };

  instances.kube-system = {
    platform-dns = platformDns {
      name = "kube-dns";
      namespace = "kube-system";
    };

    platform-storage = platformStorage "local-path";
  };

  # Under Cilium's `always` enforcement every pod without an allow rule loses
  # its traffic, including the components k3s installs in `kube-system`.
  # The selectors and ports follow the manifests k3s ships
  # (`manifests/` in `k3s-io/k3s`). The CoreDNS intents follow
  # `cluster.roles.dns.binding`. The others stay when k3s is started with
  # `--disable` for their component, and then select any pod in
  # `kube-system` that carries the component's labels.
  networkPolicy.platformIntents = lib.mkIf config.networkPolicy.enable (
    corednsIntents "k3s"
    // {
      k3s-local-path-provisioner-egress = inKubeSystem { app = "local-path-provisioner"; } {
        egress = [ apiserver ];
      };
    }
    // intents.metricsServer {
      prefix = "k3s";
      selector."k8s-app" = "metrics-server";
    }
    // intents.traefik {
      prefix = "k3s";
      selector."app.kubernetes.io/name" = "traefik";
    }
    // intents.helmInstall {
      namePrefix = "k3s-helm-install-";
      charts = [
        "traefik"
        "traefik-crd"
      ];
    }
  );
}
