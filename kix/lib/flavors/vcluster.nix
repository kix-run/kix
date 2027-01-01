# vCluster flavor, for a cluster definition that deploys into a virtual
# cluster, such as one the `vcluster` package runs.
#
# A virtual cluster has an API server of its own, and its pods run on the
# nodes of its host cluster. vCluster runs CoreDNS inside and copies Pods,
# Services, and PersistentVolumeClaims to the host. Everything else a
# platform provides, such as a load balancer controller, is the host's.
#
# vCluster copies a standard NetworkPolicy to the host only with
# `sync.toHost.networkPolicies.enabled`, which Kix cannot read.
# `cluster.flavor.vcluster.networkPolicySync = true` says it is on, and
# declares the `platform-network-policy` import that writes NetworkPolicy
# objects. vCluster never copies a CiliumNetworkPolicy.
#
# No policy inside can select the virtual cluster's API server, because it
# runs on the host. CoreDNS listens on port 1053, which a rule for port 53
# does not open when the host matches the pod port. So the host must allow
# tenant pods to reach both. The `vcluster` package writes those policies.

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
  platformNetworkPolicy = import ./platform-network-policy.nix {
    inherit lib kix;
    inherit (config.cluster) network;
  };
  platformStorage = import ./platform-storage.nix { inherit kix; };
  inherit (import ../core/error.nix { inherit lib; }) fail;
  cfg = config.cluster.flavor.vcluster;

  # An address range reserved for documentation (RFC 5737). A rule inside
  # cannot name the API server, so the rules Kix writes for it match nothing.
  unreachable = "192.0.2.0/24";
in
{
  options.cluster.flavor.vcluster = {
    networkPolicySync = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether this virtual cluster copies `NetworkPolicy` objects to its host
        cluster (`sync.toHost.networkPolicies.enabled` in the vCluster
        configuration) and the host enforces them. The `vcluster` package always
        turns the copying on. In vCluster's own Helm chart it is off by default.
        With `false`, `networkPolicy.enable = true` fails the build, because no
        policy would be enforced. Kix cannot read the setting from the cluster,
        so keep this option in sync with it.
      '';
    };
    storageClassName = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "standard";
      description = ''
        The host's `StorageClass` that volumes use by default. The virtual cluster
        must show the host's classes (`sync.fromHost.storageClasses.enabled` in the
        vCluster configuration, which the `vcluster` package turns on by default).
        With `null`, a claim names no class and gets the host's default class.
      '';
    };
  };

  config = {
    cluster.provider = lib.mkDefault "vcluster";

    cluster.roles = {
      cni = {
        binding = lib.mkDefault "exclusive";
        provider = lib.mkDefault "host cluster";
      };
      dns = {
        binding = lib.mkDefault "exclusive";
        provider = lib.mkDefault "vCluster CoreDNS";
      };
      network-policy-enforcer = lib.mkIf cfg.networkPolicySync {
        binding = lib.mkDefault "exclusive";
        provider = lib.mkDefault "host cluster";
      };
      storageClasses.binding = lib.mkDefault (
        if cfg.storageClassName == null then "absent" else "exclusive"
      );
      loadBalancer.binding = lib.mkDefault "absent";
      snapshotController.binding = lib.mkDefault "absent";
      gatewayApi.binding = lib.mkDefault "absent";
      metricsApi.binding = lib.mkDefault "absent";
      registryMirror.binding = lib.mkDefault "absent";
    };

    # Without `sync.fromHost.nodes`, a virtual cluster shows only the nodes
    # its pods run on, so a DaemonSet misses the others.
    cluster.capabilities = {
      managedControlPlane = lib.mkDefault true;
      nodeAutoscaling = lib.mkDefault false;
      privilegedContainers = lib.mkDefault false;
      daemonSets = lib.mkDefault false;
      podOwners = lib.mkDefault false;
    };

    cluster.network.apiServer = {
      cidrs = lib.mkDefault [ unreachable ];
      sources = lib.mkDefault [ { cidr = unreachable; } ];
    };

    # vCluster's CoreDNS runs here, without Kix's policies.
    networkPolicy.platformNamespaces = lib.mkDefault [ "kube-system" ];

    instances.kube-system = {
      platform-dns = platformDns {
        name = "kube-dns";
        namespace = "kube-system";
        optional = false;
        peers = [
          {
            namespace = "kube-system";
            podSelector."k8s-app" = "vcluster-kube-dns";
          }
        ];
      };

      platform-storage = lib.mkIf (cfg.storageClassName != null) (platformStorage cfg.storageClassName);

      # How Cilium on the host matches an ipBlock, tested on kind: against no
      # pod, node, or Service address, only addresses outside the cluster.
      platform-network-policy = lib.mkIf cfg.networkPolicySync (platformNetworkPolicy {
        provider = "host cluster";
        ipBlockSelectsPods = false;
        ipBlockSelectsNodes = false;
        ipBlockSeesServiceAddress = false;
        podRangeHoldsOnlyPods = true;
        nodeRangeHoldsOnlyNodes = true;
      });
    };

    # vCluster puts every namespace's pods in one host namespace, and copies a
    # budget's selector as it is. Budgets with the same selector then count
    # each other's pods, and one with an empty selector counts every pod.
    # Kubernetes evicts no pod that has two budgets.
    hooks.clusterProcessors.vcluster-disruption-budgets =
      ctx:
      let
        budgets = builtins.filter (m: m.kind or null == "PodDisruptionBudget") (
          map (r: r.rawManifest or { }) ctx.resources
        );
        # An absent selector covers no pod, an empty one every pod.
        coversAll =
          m:
          let
            selector = m.spec.selector or null;
          in
          selector != null
          && (selector.matchLabels or { }) == { }
          && (selector.matchExpressions or [ ]) == [ ];
        split = builtins.partition coversAll budgets;
        shared = builtins.filter (same: builtins.length same > 1) (
          builtins.attrValues (builtins.groupBy (m: builtins.toJSON (m.spec.selector or null)) split.wrong)
        );
      in
      {
        warnings =
          map (m: {
            rule = "library.disruptionBudgetsShareSelector";
            message =
              "PodDisruptionBudget ${m.metadata.namespace}/${m.metadata.name} has an empty selector. On the "
              + "host cluster it covers every pod of the virtual cluster, in every namespace. A pod that has "
              + "a budget of its own then has two, and Kubernetes refuses to evict it, so no node drain "
              + "ends. Give the budget the labels of the pods it is for.";
          }) split.right
          ++ map (same: {
            rule = "library.disruptionBudgetsShareSelector";
            message =
              "PodDisruptionBudgets ${
                lib.concatMapStringsSep ", " (m: "${m.metadata.namespace}/${m.metadata.name}") same
              } have the same selector. On the host cluster, each of their pods then has more than "
              + "one budget, and Kubernetes refuses to evict it, so no node drain ends. Give the "
              + "instances different names.";
          }) shared;
      };

    hooks.clusterProcessors.vcluster-network-policy = _: {
      checks = [
        (
          if (config.networkPolicy.enable or false) && !cfg.networkPolicySync then
            fail {
              clusterOption = "cluster.flavor.vcluster.networkPolicySync";
              message = "`networkPolicy.enable` is `true`, but `cluster.flavor.vcluster.networkPolicySync` is `false`. vCluster copies `NetworkPolicy` objects to the host cluster only when that is turned on, so the policies Kix generates may not be enforced.";
              fix = "If `sync.toHost.networkPolicies.enabled` is `true` in the vCluster configuration, as it always is with the `vcluster` package, set `cluster.flavor.vcluster.networkPolicySync = true;`. Otherwise turn it on there first, or set `networkPolicy.enable = false;`.";
            }
          else
            null
        )
      ];
    };
  };
}
