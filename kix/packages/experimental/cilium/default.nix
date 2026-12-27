# cilium: Cilium as the cluster's pod network (the `cni` role) and its
# CiliumNetworkPolicy enforcer (the `network-policy-enforcer` role).
#
# Who installs Cilium, the delivery, follows from cluster.roles.cni.binding,
# which a flavour sets, and the optional `platform-cilium` dependency, a
# kix.mkImport that stands for a Cilium the environment installed:
#
#   binding      platform-cilium out.helmChartConfig   delivery         emits
#   "absent"     (no dependency)                       chart            the upstream chart
#   "shadowable" { name; namespace; }                  helmChartConfig  one HelmChartConfig
#   "shadowable" null                                  none             CRD references only
#
# Every other combination is an evaluation error. In the helmChartConfig
# delivery the environment's helm-controller merges the HelmChartConfig into
# the Cilium chart it installed (RKE2: kube-system/rke2-cilium).
#
# Minimal instance, on kind created with disableDefaultCNI:
#
#   imports = [ kix.flavors.kind ];
#   cluster.roles.cni.binding = "absent";
#   instances.kube-system.cilium.package = packages.experimental.cilium;
#
# The chart delivery uses Cilium's cluster-pool IPAM unless
# values.ipam.mode selects another mode, and then takes the pool from
# cluster.network.podCidr, which the kind, k3s, and rke2 flavours default.
# Where cluster.network.loadBalancerForwardsFromPods is true (the k3s
# flavour with ServiceLB), the instance sets socketLB.hostNamespaceOnly so
# the load balancer's pods can reach Services.
# On RKE2 with `cni: cilium` in the server config, set
# cluster.flavor.rke2.cni = [ "cilium" ] and declare the instance in
# kube-system; the flavour then declares kube-system/platform-cilium. Where
# another environment installed Cilium and merges no HelmChartConfig:
#
#   cluster.roles.cni.binding = "shadowable";
#   instances.kube-system.platform-cilium.package = kix.mkImport {
#     roles = [ "cni" ];
#     out.helmChartConfig = null;
#   };
#
# Dependencies:
#   platform-cilium (optional)  the environment's Cilium, as above. Without
#                               it the instance installs the chart.
#
# Policy enforcement follows networkPolicy.enable: "always" when Kix writes
# allow rules for every namespace, "default" otherwise, including when
# networkPolicy.namespaces limits them to some namespaces. Under "always" the instance also writes
# two CiliumClusterwideNetworkPolicies: cluster DNS for every pod, and
# Cilium's health probes between nodes.
#
# Rules for named hosts (`to = "hosts"`) and Cilium's other rules that read
# DNS or HTTP pass the pods' traffic through a proxy on the node. On each
# node, `sysctl net.ipv4.conf.all.src_valid_mark
# net.ipv4.conf.default.src_valid_mark` must print `0` twice. With 1, which
# `wg-quick` and other VPN clients set, the kernel checks the sender's address
# in the routing table meant for that proxy, takes the packet for a forged
# one, and drops it. The pods then get no DNS answer at all. The proxy runs
# inside the Cilium agent, so these pods get no DNS answer while the agent
# restarts on their node (about 3 seconds in a test). A rule for a named host
# works by address, so a host that shares its address with a named one is open
# too.
#
# `out`: `out.crds.CiliumNetworkPolicy` and
# `out.crds.CiliumClusterwideNetworkPolicy` (build CRs with
# `scope.mkCR dep.out.crds.<Kind>`), and `out.netpol`, the enforcer
# contract the netpol plugin builds generated policy with. Every delivery
# provides both.
#
# Escape hatch: `values`, Helm values merged over the delivery's defaults.
# The none delivery writes no Cilium configuration and refuses them.
#
# Placement: in the chart delivery Kix renders the operator Deployment and
# derives its spread and budget. In the helmChartConfig delivery the
# environment renders the chart, so for the operator, Hubble Relay, and the
# clustermesh-apiserver, each when it runs more than one replica, the
# values carry the spread for the availability level, a budget of one pod,
# and at `node` and `zone` a rollout without surge pods. Their final values
# are checked as Kix checks the Deployments it renders.
#
# Restarts: the package sets `rollOutCiliumPods` and `operator.rollOutPods`
# in both deliveries that configure Cilium. A change to `values` that
# changes Cilium's ConfigMap then restarts the agent on every node and the
# operator. The agent reads most settings only at start, so without the
# restart a deploy succeeds while every agent keeps the old setting.
# Restarting the agent on a node that holds an L2 announcement moves that
# address to another node. A cluster that sets
# values.rollOutCiliumPods = false restarts the agents itself, with
# `kubectl -n kube-system rollout restart ds/cilium`. The operator still
# restarts unless values.operator.rollOutPods is false too.
#
# helmChartConfig delivery, failed installs: `failurePolicy` sets what
# helm-controller does when the environment's Helm job fails to install or
# upgrade Cilium. Unset, the HelmChartConfig carries no policy and the
# environment's own applies. RKE2 releases from 4 August 2026 (1.33.13,
# 1.34.10, 1.35.7, 1.36.3) set "retry" on their bundled charts. Older ones
# use helm-controller's default, "reinstall", which uninstalls the release
# first and so removes Cilium from every node until the install succeeds.
# On those, set failurePolicy = "abort".
#
# helmChartConfig delivery, a cluster that already has the HelmChartConfig:
# Kix replaces the whole of `spec.valuesContent`. Copy every setting from
# the live object into `values` before the first deploy, or that deploy
# removes them:
#
#   kubectl -n kube-system get helmchartconfig rke2-cilium \
#     -o jsonpath='{.spec.valuesContent}'
#
# `kix plan` shows valuesContent as changed even when the settings match,
# because Kix writes JSON and adds the settings it sets itself. Compare the
# settings. If another writer owns the field, the plan refuses the write and
# names the owner. Remove that writer first (see Known limits for RKE2's
# manifests directory), then `kix deploy --force-conflicts` takes the field
# over. The first deploy restarts the agents once, because it turns on
# `rollOutCiliumPods`.
#
# Upgrades, chart delivery: a deploy that moves `release` to another 1.20
# patch release restarts the agent and Envoy pods on every node, and the
# operator. Pods keep their IP addresses and identities. Going back works the
# same way: deploy the Kix release that pins the older version.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  rules = import ./netpol-rules.nix { inherit lib; };

  release = "1.20.6";

  chart = scope.helm.fetchHelmChart {
    repo = "https://helm.cilium.io/";
    name = "cilium";
    version = release;
    hash = "sha256-9wOQctxbeOA4qmMn3rN/bnT5oKZZuaIRPpYWqrdQ1Go=";
  };

  # Return how the instance delivers Cilium's configuration, given its
  # `platform-cilium` dependency or null.
  deliveryOf =
    platform-cilium:
    if platform-cilium == null then
      "chart"
    else if ((platform-cilium.out or { }).helmChartConfig or null) != null then
      "helmChartConfig"
    else
      "none";

  # Return whether Kix writes allow rules for the pods of every namespace.
  # The netpol module owns that decision and publishes it.
  policesEveryPodOf =
    clusterConfig: (clusterConfig.networkPolicy or { }).coversEveryNamespace or false;

  # Under "always" every endpoint without an allow rule loses its traffic,
  # so the default follows whether Kix writes allow rules for every pod.
  enforcementOf =
    config: policesEveryPod:
    config.values.policyEnforcementMode or (if policesEveryPod then "always" else "default");
in
{
  meta = {
    name = "cilium";
    warnings.enforcementWithoutPolicies.description = "Cilium enforces network policy on every pod while Kix does not generate policies for every namespace";
    # The chart version, which only the chart delivery deploys. In the other
    # deliveries the environment picks the Cilium version and
    # meta.compatibleWith still compares against this one.
    version = release;
    description = "Cilium: CNI and CiliumNetworkPolicy enforcer. Installs the chart, configures an environment's bundled Cilium, or uses one the environment installed";
    owner = "platform";
    # The `cni` role admits one managed claimant, which also keeps a second
    # cilium instance out of the cluster.
    roles = [
      "cni"
      "network-policy-enforcer"
    ];
    # Cilium lists the Kubernetes versions it runs end-to-end tests on in
    # its requirements page (Documentation/network/kubernetes/requirements.rst)
    # and says newer versions depend on Kubernetes' own compatibility. The
    # agent's own startup check (pkg/k8s/version) only requires 1.21, which
    # is far below any version Kix targets. No version is known to fail, so
    # none is refused. Move `supported` with `release`.
    k8s.supported = {
      minVersion = "1.33";
      maxVersion = "1.36";
      source = "the requirements page in Cilium's documentation";
    };
  };

  options = {
    values = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = ''
        Helm values, merged with `lib.recursiveUpdate` over the package's
        defaults for the delivery; a list replaces the default list.

        Chart delivery: values for the cilium chart. helmChartConfig
        delivery: the values written to the environment's HelmChartConfig,
        which its helm-controller merges over its own chart defaults. Must
        be empty when the platform-cilium dependency's out.helmChartConfig
        is null, because the instance then writes no Cilium configuration.

        When configuring Cilium through a `HelmChartConfig`, the platform's
        `helm-controller` renders the chart. For any of `operator`,
        `hubble.relay`, and `clustermesh.apiserver` running more than 1 replica,
        Kix sets `topologySpreadConstraints` for the availability level, enables
        `podDisruptionBudget` (`maxUnavailable = 1`), and (at `"node"` and
        `"zone"`) sets a `RollingUpdate` `updateStrategy` with `maxSurge = 0`.
        At `"node"` and `"zone"`, overrides in `values` must still keep replicas
        on separate nodes or zones (`[K3077]`) and must not allow surge pods
        (`[K1335]`).
      '';
    };

    failurePolicy = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.enum [
          "abort"
          "reinstall"
          "retry"
        ]
      );
      default = null;
      description = ''
        Policy that `helm-controller` follows when Cilium's Helm install or
        upgrade job fails. Kix writes this value to `spec.failurePolicy` on the
        `HelmChartConfig`, such as `kube-system/rke2-cilium` on RKE2. Setting
        `failurePolicy` fails evaluation when this instance writes no
        `HelmChartConfig` (when Kix installs the Cilium Helm chart directly, or
        when the `platform-cilium` import sets `out.helmChartConfig = null`).

        When `null` (the default), Kix omits `spec.failurePolicy` and the
        cluster's default applies. RKE2 releases from 4 August 2026 onward
        (1.33.13, 1.34.10, 1.35.7, 1.36.3, and later) default to `"retry"` on
        their bundled charts. Earlier RKE2 releases default to `"reinstall"`;
        set `"abort"` on those releases.

        - `"abort"`: leave the failed Helm release in place to fix and keep the
          running Cilium installation unchanged.
        - `"reinstall"`: uninstall the Helm release and install it again. No
          node runs Cilium until the reinstall succeeds: open connections keep
          working, while new pods get no networking.
        - `"retry"`: retry the install or upgrade without uninstalling Cilium.
          RKE2 releases before 4 August 2026 do not recognize `"retry"`, and
          their API server rejects the `HelmChartConfig`.
      '';
    };

    clusterDnsEgress = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Allow every pod in the cluster to reach cluster DNS, as the
        CiliumClusterwideNetworkPolicy `cilium-cluster-dns-egress`. Emitted
        only when the instance configures Cilium (chart or helmChartConfig
        delivery) and the effective `policyEnforcementMode` is "always",
        which is the default when `networkPolicy.enable` is `true` and
        `networkPolicy.namespaces` is `null`.

        In that mode every pod in the cluster is in default deny, including
        the ones Kix never writes a policy for: a `kubectl run` debug pod,
        an operator's own Job, anything in a namespace Kix does not manage.
        Kix writes DNS egress for the workloads it renders and for nothing
        else, so without this those pods cannot resolve a name, and the
        failure reads as a DNS outage rather than as a policy decision.

        When `networkPolicy.namespaces` is set, `policyEnforcementMode`
        defaults to `"default"` and Kix omits this policy. Under a listed
        namespace's default-deny policy, a pod that no policy selects (such
        as a `kubectl run` debug pod) cannot reach cluster DNS.

        Set it false to write that policy yourself.
      '';
    };
  };

  # A warning because another tool may write the allow rules. Candidate for
  # an evaluation error with an explicit opt-in for that case.
  warnings =
    {
      config,
      clusterConfig,
      deps,
      ...
    }:
    let
      netpolEnabled = (clusterConfig.networkPolicy or { }).enable or false;
      policesEveryPod = policesEveryPodOf clusterConfig;
    in
    lib.optional
      (
        deliveryOf (deps.platform-cilium or null) != "none"
        && enforcementOf config policesEveryPod == "always"
        && !policesEveryPod
        && !(config.values.policyAuditMode or false)
      )
      (
        if netpolEnabled then
          {
            rule = "enforcementWithoutPolicies";
            option = "values.policyEnforcementMode";
            message = "values.policyEnforcementMode is \"always\" while networkPolicy.namespaces limits policy generation to listed namespaces. Kix configured Cilium to enforce network policy on every pod in the cluster, and generated no policies in unlisted namespaces. Unless another tool installs policies there, Cilium will block all pod traffic in unlisted namespaces (except cluster DNS when clusterDnsEgress is true).";
            fix = "Remove values.policyEnforcementMode so Cilium enforces policies only on pods that a policy selects, set values.policyAuditMode = true to log drops without blocking traffic, or remove networkPolicy.namespaces so Kix generates policies in every namespace.";
          }
        else
          {
            rule = "enforcementWithoutPolicies";
            option = "values.policyEnforcementMode";
            message = "values.policyEnforcementMode is \"always\", while networkPolicy.enable is false. Kix configured Cilium to enforce network policies on every pod and generated no pod network policies. Unless another tool installs network policies, Cilium will block all pod traffic (except cluster DNS when clusterDnsEgress is true).";
            fix = "Set networkPolicy.enable = true in the cluster definition so Kix generates pod policies, set values.policyAuditMode = true to log without blocking traffic, or remove values.policyEnforcementMode.";
          }
      );

  build =
    {
      config,
      scope,
      clusterConfig,
      platform-cilium ? null,
      ...
    }:
    let
      binding = (clusterConfig.cluster.roles.cni or { }).binding or null;
      podCidr = clusterConfig.cluster.network.podCidr;
      forwardsFromPods = clusterConfig.cluster.network.loadBalancerForwardsFromPods;
      policesEveryPod = policesEveryPodOf clusterConfig;

      environmentOut = if platform-cilium == null then { } else platform-cilium.out or { };
      # A missing key is an error below rather than the none delivery, so a
      # misspelt key cannot drop the HelmChartConfig.
      helmChartConfigRef = environmentOut.helmChartConfig or null;
      isHelmChartConfigRef =
        v:
        builtins.isAttrs v && builtins.isString (v.name or null) && builtins.isString (v.namespace or null);

      delivery = deliveryOf platform-cilium;

      # The modes Cilium's agent accepts. The build branches on the mode, so
      # an unknown one is refused below.
      enforcementModes = [
        "default"
        "always"
        "never"
      ];
      effectiveEnforcement = enforcementOf config policesEveryPod;
      effectiveAudit = config.values.policyAuditMode or false;
      # The chart's default IPAM mode.
      ipamMode = config.values.ipam.mode or "cluster-pool";

      # The operator is leader-elected, so a second replica is a warm
      # standby. The chart gives it a required hostname anti-affinity, so
      # a second replica on a single-node cluster stays Pending; the
      # availability level is "none" there.
      operatorReplicas = kix.availability.pick availability {
        none = 1;
        pod = 1;
        node = 2;
        zone = 2;
      };

      # Values the package sets in both deliveries that configure Cilium.
      # No `ipam` here: RKE2's chart sets `ipam.mode = "kubernetes"`, which
      # ignores a cluster-pool list unless `ipam.mode` is set beside it.
      configureValues = {
        policyEnforcementMode = effectiveEnforcement;
        policyAuditMode = false;
        operator = {
          replicas = operatorReplicas;
          rollOutPods = true;
        }
        # The chart's strategy surges, and its required hostname
        # anti-affinity, like Kix's spread at `node` and `zone`, leaves a
        # surge pod no node to run on. The rollout then replaces one pod at
        # a time.
        // lib.optionalAttrs (kix.availability.atLeast "node" availability) {
          updateStrategy = {
            type = "RollingUpdate";
            rollingUpdate = {
              maxSurge = 0;
              maxUnavailable = 1;
            };
          };
        };
        rollOutCiliumPods = true;
      }
      # With socket-level load balancing on in pods (kube-proxy
      # replacement), Cilium translates a Service address only at
      # `connect()` and does not translate pod packets one by one. A load
      # balancer pod that rewrites packets to a cluster IP itself then
      # reaches no backend. Restricting the socket-level load balancer to
      # the host turns the per-packet translation on for pods.
      // lib.optionalAttrs forwardsFromPods {
        socketLB.hostNamespaceOnly = true;
      };

      chartValues = lib.recursiveUpdate configureValues (
        lib.optionalAttrs (ipamMode == "cluster-pool") {
          ipam.operator.clusterPoolIPv4PodCIDRList = [ podCidr ];
        }
        // {
          # The operator runs on the host network, so its metrics port
          # (chart default on) is a host port that nothing scrapes.
          operator.prometheus.enabled = false;
          # The chart's default Hubble TLS (`hubble.tls.auto.method = "helm"`)
          # generates certificates at template time, so every render differs.
          hubble.enabled = false;
          # Since 1.17 the chart defaults `tls.secretsNamespace` to a dedicated
          # `cilium-secrets` Namespace (plus a Role/RoleBinding inside it) for
          # TLS-aware CiliumNetworkPolicies and ingress/gateway TLS interception.
          # Kix uses none of that, and a foreign namespace would have to exist in
          # every cluster scope, so the unused secrets namespace points at the
          # instance's own namespace and nothing is created.
          tls.secretsNamespace = {
            create = false;
            name = scope.namespaceName;
          };
        }
      );

      # The Deployments the Cilium chart renders that can run more than one
      # replica: `path` is where their values sit, `selector` the chart's
      # Deployment selector, which every pod carries, and `runs` whether the
      # values turn the Deployment on. The chart default for each is one
      # replica, except the operator, which the package sets by level.
      chartDeployments = [
        {
          what = "The cilium-operator Deployment";
          path = [ "operator" ];
          selector = {
            "io.cilium/app" = "operator";
            name = "cilium-operator";
          };
          runs = true;
          defaultReplicas = operatorReplicas;
        }
        {
          what = "The hubble-relay Deployment";
          path = [
            "hubble"
            "relay"
          ];
          selector.k8s-app = "hubble-relay";
          runs = (config.values.hubble.enabled or false) && (config.values.hubble.relay.enabled or false);
          defaultReplicas = 1;
        }
        {
          what = "The clustermesh-apiserver Deployment";
          path = [
            "clustermesh"
            "apiserver"
          ];
          selector.k8s-app = "clustermesh-apiserver";
          runs = config.values.clustermesh.useAPIServer or false;
          defaultReplicas = 1;
        }
      ];
      userValuesAt = d: lib.attrByPath d.path { } config.values;
      finalReplicasOf = d: (userValuesAt d).replicas or d.defaultReplicas;

      # In the helmChartConfig delivery the environment renders the chart,
      # so Kix derives no spread, budget, or rollout for its Deployments.
      # The values carry what the derivation would give each one that runs
      # more than one replica: the spread for the availability level, a
      # budget of one pod, and at `node` and `zone` a rollout that starts
      # no surge pod. In the chart delivery Kix renders the Deployments and
      # derives all three.
      placementOf =
        d:
        lib.setAttrByPath d.path (
          {
            topologySpreadConstraints = kix.availability.spreadConstraints {
              level = availability;
              inherit (d) selector;
              topology = clusterConfig.cluster.topology;
              kind = "Deployment";
            };
            podDisruptionBudget = {
              enabled = true;
              maxUnavailable = 1;
            };
          }
          // lib.optionalAttrs (kix.availability.atLeast "node" availability) {
            updateStrategy = {
              type = "RollingUpdate";
              rollingUpdate = {
                maxSurge = 0;
                maxUnavailable = 1;
              };
            };
          }
        );
      derivedPlacement = builtins.foldl' lib.recursiveUpdate { } (
        map placementOf (
          builtins.filter (
            d: delivery == "helmChartConfig" && d.runs && finalReplicasOf d > 1
          ) chartDeployments
        )
      );

      values = lib.recursiveUpdate (lib.recursiveUpdate (
        if delivery == "chart" then chartValues else configureValues
      ) derivedPlacement) config.values;

      # Each Deployment's final placement and rollout in the
      # helmChartConfig delivery, after `values`, checked as Kix checks
      # the Deployments it renders. The chart's default rollouts surge.
      # With an external kvstore the chart rolls the clustermesh-apiserver
      # out with `Recreate`.
      problemsOf =
        d:
        let
          final = lib.attrByPath d.path { } values;
          recreates =
            d.path == [
              "clustermesh"
              "apiserver"
            ]
            && (final.kvstoremesh.kvstoreMode or null) == "external";
        in
        kix.availability.operandProblems {
          level = availability;
          inherit (d) what;
          option = "values.${lib.concatStringsSep "." d.path}";
          replicas = final.replicas or 1;
          podSpec = lib.filterAttrs (
            n: v:
            v != null
            && builtins.elem n [
              "topologySpreadConstraints"
              "affinity"
            ]
          ) final;
          podLabels = d.selector;
          namespace = scope.namespaceName;
          topology = clusterConfig.cluster.topology;
          zones = clusterConfig.cluster.capabilities.availabilityZones or null;
          strategy =
            if recreates then
              { type = "Recreate"; }
            else
              {
                type = "RollingUpdate";
              }
              // (final.updateStrategy or { });
        };
      operatorProblems = lib.optionals (delivery == "helmChartConfig") (
        builtins.concatMap problemsOf (builtins.filter (d: d.runs) chartDeployments)
      );

      checks =
        if operatorProblems != [ ] then
          scope.fail operatorProblems
        else if binding == null then
          scope.fail {
            clusterOption = "cluster.roles.cni.binding";
            message = "installs or uses Cilium as the pod network, but cluster.roles.cni.binding is unset, so Kix cannot tell whether the cluster already runs a CNI.";
            fix = "Use a flavour, or set cluster.roles.cni.binding = \"absent\" on a cluster created without a CNI (kind with disableDefaultCNI).";
          }
        else if platform-cilium != null && !(environmentOut ? helmChartConfig) then
          scope.fail {
            message = "dependency platform-cilium has no out.helmChartConfig.";
            fix = "Set it to { name; namespace; }, the HelmChartConfig the environment's helm-controller merges into its Cilium chart, or to null if the environment reads none.";
          }
        else if helmChartConfigRef != null && !(isHelmChartConfigRef helmChartConfigRef) then
          scope.fail {
            message = "dependency platform-cilium has out.helmChartConfig = ${builtins.toJSON helmChartConfigRef}.";
            fix = "It takes { name; namespace; } as strings, or null.";
          }
        else if platform-cilium != null && binding != "shadowable" then
          scope.fail {
            clusterOption = "cluster.roles.cni.binding";
            message = "dependency platform-cilium says the environment installed Cilium, but cluster.roles.cni.binding is ${builtins.toJSON binding}. An environment-installed Cilium is a shadowable cni binding: the environment runs the CNI and this instance configures or uses it.";
            fix = "Set cluster.roles.cni.binding = \"shadowable\", or remove the platform-cilium import so the instance installs the chart.";
          }
        else if binding == "shadowable" && platform-cilium == null then
          scope.fail {
            clusterOption = "cluster.roles.cni.binding";
            message = "cluster.roles.cni.binding is \"shadowable\", but no platform-cilium dependency says the environment's CNI is Cilium.";
            fix = "If it is, declare it: on RKE2 set cluster.flavor.rke2.cni = [ \"cilium\" ]; elsewhere add instances.<namespace>.platform-cilium.package = kix.mkImport { roles = [ \"cni\" ]; out.helmChartConfig = null; }. If an import for the environment's Cilium already exists under another name, point this instance at it with deps.platform-cilium = ref.<namespace>.<instance> instead of adding a second import. An import declared with optional = true answers this optional dependency only after something else activates it, so remove optional = true from it. If it is another CNI, a cilium instance cannot stand for it: remove the instance, or set the binding to \"exclusive\".";
          }
        else if delivery == "helmChartConfig" && scope.namespaceName != helmChartConfigRef.namespace then
          scope.fail {
            message = "writes HelmChartConfig ${helmChartConfigRef.name}, which the environment reads only in namespace ${helmChartConfigRef.namespace}.";
            fix = "Declare the instance under instances.${helmChartConfigRef.namespace}.";
          }
        else if delivery == "none" && config.values != { } then
          scope.fail {
            option = "values";
            message = "does not install or configure Cilium: the platform-cilium dependency's out.helmChartConfig is null, so the environment's Cilium keeps its own settings and `values` would be ignored.";
            fix = "Remove `values`, or set the import's out.helmChartConfig if the environment merges a HelmChartConfig into its Cilium chart (on RKE2: cluster.flavor.rke2.cni = [ \"cilium\" ]).";
          }
        else if delivery != "helmChartConfig" && config.failurePolicy != null then
          scope.fail {
            option = "failurePolicy";
            message =
              if delivery == "chart" then
                "failurePolicy is set, but this instance installs the Cilium Helm chart directly and writes no HelmChartConfig. Only a HelmChartConfig (such as kube-system/rke2-cilium on RKE2) has spec.failurePolicy."
              else
                "failurePolicy is set, but the platform-cilium dependency has out.helmChartConfig = null, so this instance does not configure Cilium or write a HelmChartConfig.";
            fix =
              if delivery == "chart" then
                "Remove `failurePolicy`, or if RKE2 installs Cilium on this cluster, use `kix.flavors.rke2` with `cluster.flavor.rke2.cni = [ \"cilium\" ]`."
              else
                "Remove `failurePolicy`, or set the `platform-cilium` import's `out.helmChartConfig` to `{ name = \"<name>\"; namespace = \"<namespace>\"; }` if `helm-controller` merges a HelmChartConfig into Cilium (on RKE2: `cluster.flavor.rke2.cni = [ \"cilium\" ]`).";
          }
        else if !(builtins.elem effectiveEnforcement enforcementModes) then
          scope.fail {
            option = "values.policyEnforcementMode";
            message = "values.policyEnforcementMode is ${builtins.toJSON effectiveEnforcement}.";
            fix = "Cilium accepts \"default\", \"always\", or \"never\".";
          }
        else if !(builtins.isBool effectiveAudit) then
          scope.fail {
            option = "values.policyAuditMode";
            message = "values.policyAuditMode is ${builtins.toJSON effectiveAudit}.";
            fix = "It takes true or false.";
          }
        else if delivery == "chart" && ipamMode == "cluster-pool" && podCidr == null then
          scope.fail {
            clusterOption = "cluster.network.podCidr";
            message = "installs Cilium with cluster-pool IPAM and needs the pod range.";
            fix = "Set cluster.network.podCidr to the range the cluster assigns pods: kind's networking.podSubnet, RKE2's cluster-cidr (default 10.42.0.0/16), kubeadm's --pod-network-cidr. The kind, k3s, and rke2 flavours set their defaults. Or select another IPAM mode in values.ipam.mode.";
          }
        else
          null;

      # Return whether the agent and the operator, which both name a port
      # "health", are the only chart workloads that share a port name. The
      # chart also names a port "prometheus" on the agent, the operator, and
      # Hubble Relay, "grpc" on Hubble Relay and Hubble UI, and "http" and
      # "grpc" on the SPIRE agent and server. The `or` values are the chart's
      # defaults.
      onlyHealthPortClashes =
        let
          hubble = values.hubble or { };
          prometheusPorts = [
            (values.prometheus.enabled or false)
            (values.operator.prometheus.enabled or true)
            ((hubble.relay.enabled or false) && (hubble.relay.prometheus.enabled or false))
          ];
        in
        (values.operator.enabled or true)
        && lib.count lib.id prometheusPorts < 2
        && !((hubble.relay.enabled or false) && (hubble.ui.enabled or false))
        && !(values.authentication.mutual.spire.enabled or false);

      resources = scope.helm.importChart {
        inherit chart scope values;
        releaseName = "cilium";
        includeCrds = true;
        # The rule compares the port names of the whole instance, so one
        # entry on the agent covers every clash in it. The entry applies only
        # while "health" is the one name the chart uses twice.
        accept = lib.optionalAttrs onlyHealthPortClashes {
          "DaemonSet/cilium" = [
            {
              rule = "architecture.consistentPortNames";
              reason = "The Cilium 1.20.6 Helm chart names both the agent's health port and the operator's port 9234 \"health\", with no chart value to rename either.";
            }
          ];
        };
      };

      # The chart installs Cilium's CRDs at runtime (the agent's
      # INSTALL_CRDS), so they are not in the rendered chart. In the chart
      # delivery the references wait for every chart workload, so policies
      # apply only once the whole Cilium stack is Ready.
      installedBy = if delivery == "chart" then resources.workloads else null;

      cnpCrd = scope.mkCRDRef {
        group = "cilium.io";
        kind = "CiliumNetworkPolicy";
        plural = "ciliumnetworkpolicies";
        version = "v2";
        crdScope = "Namespaced";
        inherit installedBy;
        # The agent enforces each policy. Outside the chart delivery the
        # environment runs Cilium, which Kix does not name.
        controller = installedBy;
        readiness = rules.policyReadiness;
        holdsData = false;
        usesAtLeast = _: { };
      };

      ccnpCrd = scope.mkCRDRef {
        group = "cilium.io";
        kind = "CiliumClusterwideNetworkPolicy";
        plural = "ciliumclusterwidenetworkpolicies";
        version = "v2";
        crdScope = "Cluster";
        inherit installedBy;
        controller = installedBy;
        readiness = rules.policyReadiness;
        holdsData = false;
        usesAtLeast = _: { };
      };

      # Under "always", a `kubectl run` debug pod, an operator's own Job, or
      # anything in a namespace Kix does not manage gets no DNS egress from
      # Kix. This allow rule lets them resolve names. Under "default" a
      # policy selecting every endpoint would put each one into egress
      # default deny, so it is emitted only under "always".
      clusterDnsEgress =
        if config.clusterDnsEgress && delivery != "none" && effectiveEnforcement == "always" then
          scope.mkCR ccnpCrd {
            name = "cilium-cluster-dns-egress";
            spec = {
              endpointSelector = { };
              egress = [ (rules.mkRules scope.dnsPeers).dnsEgressRule ];
            };
          }
        else
          null;

      # Under "always" Cilium's health endpoint is in default deny too, and
      # its probes between nodes fail. Cilium's documentation pairs that
      # mode with this rule.
      clusterHealth =
        if delivery != "none" && effectiveEnforcement == "always" then
          scope.mkCR ccnpCrd {
            name = "cilium-health-probes";
            spec = {
              endpointSelector.matchLabels."reserved:health" = "";
              ingress = [
                {
                  fromEntities = [
                    "health"
                    "remote-node"
                  ];
                }
              ];
              egress = [
                {
                  toEntities = [
                    "health"
                    "remote-node"
                  ];
                }
              ];
            };
          }
        else
          null;

      clusterPolicies = lib.filterAttrs (_: p: p != null) { inherit clusterDnsEgress clusterHealth; };
      clusterPolicyRequires = builtins.attrValues clusterPolicies;

      crdParts = {
        ciliumNetworkPolicies = cnpCrd;
        ciliumClusterwideNetworkPolicies = ccnpCrd;
      };

      out = {
        crds = {
          CiliumNetworkPolicy = cnpCrd;
          CiliumClusterwideNetworkPolicy = ccnpCrd;
        };
        netpol = rules.mkNetpolOut {
          inherit cnpCrd ccnpCrd;
          inherit (kix) keys;
        };
      };

      chartParts = resources.mkParts {
        root = resources.get "DaemonSet" "cilium";
        extraParts = {
          crds = crdParts;
        }
        // clusterPolicies;
        # The clusterwide policies hang off nothing in the chart, so root
        # names them.
        extraRequires = clusterPolicyRequires;
        inherit out;
      };

      helmChartConfigCrd = scope.mkCRDRef {
        group = "helm.cattle.io";
        kind = "HelmChartConfig";
        plural = "helmchartconfigs";
        version = "v1";
        holdsData = false;
        # The environment's helm-controller reads it, outside Kix.
        controller = null;
        usesAtLeast = _: { };
      };

      helmChartConfig = scope.mkCR helmChartConfigCrd {
        name = helmChartConfigRef.name;
        # The environment's helm-controller merges these values into the
        # Cilium it installs. Deleting the HelmChartConfig resets that Cilium
        # to the environment's defaults, which can cut the cluster's pod
        # network, so removing the instance leaves it on the cluster.
        whenRemoved = "keep";
        spec = {
          valuesContent = builtins.toJSON values;
        }
        // lib.optionalAttrs (config.failurePolicy != null) {
          inherit (config) failurePolicy;
        };
      };

      helmChartConfigParts = {
        crds = crdParts // {
          helmChartConfigs = helmChartConfigCrd;
        };
        inherit helmChartConfig;
        root = {
          resource = helmChartConfig;
          requires = [
            cnpCrd
            ccnpCrd
          ]
          ++ clusterPolicyRequires;
          inherit out;
        };
      }
      // clusterPolicies;

      noneParts = {
        crds = crdParts;
        root = {
          resource = cnpCrd;
          requires = [ ccnpCrd ];
          inherit out;
        };
      };

      parts =
        if delivery == "chart" then
          chartParts
        else if delivery == "helmChartConfig" then
          helmChartConfigParts
        else
          noneParts;
    in
    builtins.seq checks parts;
}
