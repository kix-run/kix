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
# `cluster.network.loadBalancerForwardsFromPods = false`.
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

  apiserver = {
    to = "apiserver";
  };
  tcp = port: {
    inherit port;
    protocol = "TCP";
  };
  inKubeSystem =
    podSelector: intent:
    {
      namespace = "kube-system";
      inherit podSelector;
    }
    // intent;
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

    platform-storage = {
      package = kix.mkImport {
        kind = "StorageClass";
        apiVersion = "storage.k8s.io/v1";
        roles = [ "storageClasses" ];
        out = {
          storageClassName = "local-path";
          name = "local-path";
        };
      };
    };
  };

  # Under Cilium's `always` enforcement every pod without an allow rule loses
  # its traffic, including the components k3s installs in `kube-system`.
  # The selectors and ports follow the manifests k3s ships
  # (`manifests/` in `k3s-io/k3s`). An intent for a component that k3s
  # was told to `--disable` selects no pods.
  networkPolicy.platformIntents = lib.mkIf config.networkPolicy.enable (
    {
      k3s-coredns-egress = inKubeSystem { "k8s-app" = "kube-dns"; } {
        egress = [
          apiserver
          {
            to = "world";
            ports = [
              {
                port = 53;
                protocol = "UDP";
              }
              (tcp 53)
              (tcp 443)
            ];
          }
        ];
      };
      # Pods and node resolvers query CoreDNS. The `cluster` entity names the
      # nodes as well as the pods.
      k3s-coredns-ingress = inKubeSystem { "k8s-app" = "kube-dns"; } {
        ingress = [
          {
            from = "world";
            entities = [ "cluster" ];
            ports = [
              {
                port = 53;
                protocol = "UDP";
              }
              (tcp 53)
            ];
          }
        ];
      };

      k3s-local-path-provisioner-egress = inKubeSystem { app = "local-path-provisioner"; } {
        egress = [ apiserver ];
      };

      # The `apiserver` egress target also permits `host` and `remote-node`
      # identities on all ports, which covers scraping each kubelet on 10250.
      k3s-metrics-server-egress = inKubeSystem { "k8s-app" = "metrics-server"; } {
        egress = [ apiserver ];
      };
      # The `cluster` entity includes the host-networked API server calling
      # metrics-server.
      k3s-metrics-server-ingress = inKubeSystem { "k8s-app" = "metrics-server"; } {
        ingress = [
          {
            from = "world";
            entities = [ "cluster" ];
            ports = [ (tcp 10250) ];
          }
        ];
      };

      k3s-traefik-egress = inKubeSystem { "app.kubernetes.io/name" = "traefik"; } {
        egress = [
          apiserver
          # Proxies to backends on any port in any namespace.
          { to = "all-pods"; }
        ];
      };
      k3s-traefik-ingress = inKubeSystem { "app.kubernetes.io/name" = "traefik"; } {
        ingress = [
          {
            from = "world";
            ports = [
              (tcp 8000)
              (tcp 8443)
            ];
          }
          # In-cluster clients and traffic SNATed from a node. The `cluster`
          # entity names the nodes as well as the pods.
          {
            from = "world";
            entities = [ "cluster" ];
            ports = [
              (tcp 8000)
              (tcp 8443)
            ];
          }
        ];
      };
    }
    // lib.listToAttrs (
      map
        (chart: {
          name = "k3s-helm-install-${chart}-egress";
          value = inKubeSystem { "helmcharts.helm.cattle.io/chart" = chart; } {
            egress = [ apiserver ];
          };
        })
        [
          "traefik"
          "traefik-crd"
        ]
    )
  );
}
