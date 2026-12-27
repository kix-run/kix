# Network policy as a plugin: declare the `networkPolicy.*` options and
# register the netpol hooks. The workload interceptor writes each workload's
# policies and returns them as `requires`, so they are in place before its
# pods. The instance processor adds the policies that need the whole instance.
# The cluster processor writes the default deny, the platform intents, the
# scrape and consumer ingress policies, and the checks that an enforcer exists
# and that every scrape path could be derived.
#
# `enforcerProviderOf` is the one lookup of the enforcer, the provider of the
# `network-policy-enforcer` role. `enforcerFor` binds the cluster's DNS peers
# and gives the enforcer's own instance none. The plugin publishes it and the
# enforcer's policy kinds through the core options `networkPolicyEnforcer.*`,
# which `eval/instance.nix` and `eval/cluster.nix` read.

{
  config,
  lib,
  ...
}:

let
  inherit (import ../../core/error.nix { inherit lib; }) fail ownWarnings;
  cfg = config.networkPolicy;

  interface = import ./interface.nix { inherit lib; };
  derive = import ./derive.nix { inherit lib; };
  scrape = import ./scrape.nix { inherit lib; };

  enforcerRole = "network-policy-enforcer";

  inherit (cfg) enforced;

  # Return whether Kix writes network policy for the pods in `nsName`: in
  # every namespace while `networkPolicy.namespaces` is null, otherwise in
  # the listed ones. A namespaced policy selects pods only in its own
  # namespace, so each hook checks the namespace it writes a policy into.
  inScope = nsName: cfg.namespaces == null || builtins.elem nsName cfg.namespaces;

  # Return the namespace whose pods a platform intent selects, or null for a
  # clusterwide intent without `targetNamespace`, which selects pods in
  # every namespace. A clusterwide intent ignores `namespace`.
  intentNamespaceOf =
    intent:
    if (intent.scope or "namespaced") == "clusterwide" then
      intent.targetNamespace or null
    else
      intent.namespace or null;

  # Return the namespaces where Kix isolates every pod with
  # `<namespace>-default-deny`: those that hold an active instance Kix
  # deploys (`cluster.deployedNsNames`) or that the cluster definition
  # declares, except `platformNamespaces`. Imports run on pods Kix does not
  # deploy, and a platform namespace runs pods the platform changes, so a
  # default deny there would cut traffic Kix cannot see. Default deny,
  # scrape ingress, and caller ingress all read this list.
  defaultDenyNamespacesOf =
    cluster:
    lib.optionals cfg.defaultDeny (
      builtins.filter (
        nsName:
        (builtins.elem nsName cluster.deployedNsNames || config.namespaces ? ${nsName})
        && !(builtins.elem nsName cfg.platformNamespaces)
        && inScope nsName
      ) cluster.realNsNames
    );

  # An exclusive `cni` binding means the environment owns the pod network, so
  # a `cilium` instance would be refused. The missing-enforcer error must not
  # recommend one there.
  cniRole = config.cluster.roles.cni or { };
  cniExclusive = (cniRole.binding or null) == "exclusive";
  cniName =
    if (cniRole.provider or null) != null then "`${cniRole.provider}`" else "managed by the platform";

  ciliumFix =
    "Declare a `cilium` instance (`instances.kube-system.cilium.package = packages.experimental.cilium;`), or set `networkPolicy.enable = false`. "
    + "If the cluster already runs Cilium, set `cluster.flavor.rke2.cni = [ \"cilium\" ]` on RKE2, or set "
    + "`cluster.roles.cni.binding = \"shadowable\"` and declare a `platform-cilium` import so the `cilium` instance uses the existing installation.";

  exclusiveCniFix =
    "Set `networkPolicy.enable = false`. This cluster's pod network is ${cniName} (`cluster.roles.cni.binding = \"exclusive\"`), "
    + "so Kix cannot install Cilium here, and no built-in network policy enforcer is active for this cluster. "
    + "On EKS, enable network policy in the Amazon VPC CNI add-on and set `cluster.flavor.eks.networkPolicy = \"vpc-cni\"`; on GKE, include `kix.flavors.gke` or `kix.flavors.gke-autopilot` in `modules`. "
    + "If you disabled the built-in CNI so Kix can install Cilium, set `cluster.roles.cni.binding = \"absent\"` and add `packages.experimental.cilium` under `instances`. "
    + "If the cluster already runs Cilium, set `cluster.roles.cni.binding = \"shadowable\"`, add a `platform-cilium` import, and add `packages.experimental.cilium` under `instances`.";

  # Return the enforcer's role lookup, `{ ns, inst, out }`, or null when no
  # instance claims the role.
  enforcerProviderOf = cluster: cluster.findRoleProvider enforcerRole;

  # Return the cluster's enforcer as an instance at
  # `namespaceName`/`instanceName` uses it: its `out` with `netpol` bound to
  # the cluster's DNS peers, and with a check on the fields of each intent.
  # Return null when network policy is off, when no instance claims the role,
  # and for the enforcer's own instance, so that it does not depend on itself.
  # A caller outside any instance passes no names.
  enforcerFor =
    cluster:
    {
      namespaceName ? null,
      instanceName ? null,
    }:
    let
      provider = enforcerProviderOf cluster;
    in
    if
      !cfg.enable || provider == null || (provider.ns == namespaceName && provider.inst == instanceName)
    then
      null
    else
      interface.checkingIntents (
        if instanceName == null then null else "${namespaceName}/${instanceName}"
      ) (interface.bindDnsPeers cluster.dnsPeers provider.out);

  # Return the enforcer that package code at `namespaceName` sees as
  # `scope.networkPolicyEnforcer`. Outside `networkPolicy.namespaces` it is
  # null, so a package there builds as it does with network policy off.
  packageEnforcerFor =
    cluster: names:
    if (names.namespaceName or null) != null && !(inScope names.namespaceName) then
      null
    else
      enforcerFor cluster names;

  # Return the policy kinds that count as a namespace's network policy:
  # `NetworkPolicy` and the kinds the enforcer applies. The enforcer applies
  # its kinds whether or not Kix writes policies, so this ignores `enable`.
  policyKindsFor =
    cluster:
    let
      provider = enforcerProviderOf cluster;
    in
    [ "NetworkPolicy" ] ++ (if provider == null then [ ] else provider.out.netpol.policyKinds or [ ]);
in
{
  options.networkPolicy = lib.mkOption {
    type = lib.types.submodule (
      { config, ... }:
      {
        options = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Automatically generate network policies from the cluster's dependency graph using the active `network-policy-enforcer` provider (`CiliumNetworkPolicy` with Cilium, or standard `NetworkPolicy` on GKE and EKS).";
          };
          namespaces = lib.mkOption {
            type = lib.types.nullOr (lib.types.listOf lib.types.str);
            default = null;
            example = [ "app-dev" ];
            description = ''
              Namespaces where Kix generates network policies, or `null` (the
              default) for every namespace. Use this option to roll out network
              policy one namespace at a time on a running cluster, then remove
              it to enforce policy across every namespace.

              When set, Kix omits `<namespace>-default-deny` and pod policies in
              unlisted namespaces, and sets `scope.networkPolicyEnforcer` to
              `null` for instances there. Pods in listed namespaces still get
              allow rules for traffic to and from other namespaces. When Kix
              configures Cilium, setting `namespaces` keeps Cilium's
              `policyEnforcementMode` at `"default"` (unless
              `values.policyEnforcementMode` overrides it), so Cilium enforces
              policies only on pods that a policy selects.
            '';
          };
          defaultDeny = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Write a `<namespace>-default-deny` policy in every namespace that
              contains an active deployed instance or is declared under
              `namespaces`, except namespaces listed in `platformNamespaces`.
              Namespaces that contain only `kix.mkImport` instances or inactive
              `optional` instances do not get a default-deny policy.
            '';
          };
          directions = lib.mkOption {
            type = lib.types.enum [
              "ingress"
              "egress"
              "both"
            ];
            default = "both";
            description = "Which policy directions to generate.";
          };
          namedHosts = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Limit pods to the host of each store, mail server, or other
              service outside the cluster that their instance names, such as
              the host of an `s3Bucket` import. By default a policy allows
              every address on the service's port. A store or server that
              redirects to another host stops working.

              A policy still allows every address on the port where Kix does
              not know each host the software calls: for an AWS bucket (its
              client picks the host), a repository address in a Secret, a
              MongoDB server, an OpenID Connect provider, and an
              Alertmanager's receivers. The same goes for a service at an IP
              address, and the build then warns. A pod
              whose package opens a port for other calls too keeps that rule,
              such as GlitchTip and Rocket.Chat on 443, and Harbor's core and
              jobservice on their `outsidePorts`.

              With Cilium, first run `sysctl net.ipv4.conf.all.src_valid_mark
              net.ipv4.conf.default.src_valid_mark` on every node. It must
              print `0` twice. WireGuard's `wg-quick` and other VPN clients
              set these to `1`, and the kernel then drops every DNS lookup of
              the pods that such a policy selects. These pods look names up
              through Cilium's DNS proxy, which runs in the Cilium agent, so
              they get no DNS answer while the agent restarts on their node
              (about 3 seconds in a test). The rule works by address, so a
              host that shares its address with a named one is open too.

              A standard `NetworkPolicy` cannot name a host, so on GKE and EKS
              the pods still reach every address on the port.
            '';
          };
          enforced = lib.mkOption {
            type = lib.types.attrsOf lib.types.bool;
            readOnly = true;
            internal = true;
            default = {
              ingress = config.directions != "egress";
              egress = config.directions != "ingress";
            };
            description = ''
              `directions` as `{ ingress; egress; }`, the directions default
              deny and every derived policy cover. The netpol plugin's policy
              builders take it, and `kix.operandPolicy` reads it through
              `scope.networkPolicyEnforced`.
            '';
          };
          coversEveryNamespace = lib.mkOption {
            type = lib.types.bool;
            readOnly = true;
            internal = true;
            default = config.enable && config.namespaces == null;
            description = ''
              Whether Kix generates network policy in every namespace. The
              `cilium` package reads it to choose its default
              `policyEnforcementMode`.
            '';
          };
          platformNamespaces = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "kube-system" ];
            description = ''
              Namespaces where the cluster platform manages its own pods, such
              as `kube-system` on managed cloud providers. Kix omits
              `<namespace>-default-deny` in these namespaces so platform pods
              are not blocked. Any workload Kix deploys in these namespaces
              still gets its own generated policies, which isolate only that
              workload's pods. Defaults to `[ "kube-system" ]` on the `gke`,
              `gke-autopilot`, `eks`, and `aks` flavors. Use `platformIntents`
              to write policies for platform-managed pods.
            '';
          };
          platformIntents = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
            description = ''
              Allowed ingress and egress rules for pods managed outside Kix,
              such as CoreDNS or `local-path-provisioner` in kind. Each entry
              selects pods by label and lists the traffic they need, and the
              cluster's network policy enforcer turns it into a policy
              resource. Built-in flavors set entries for pre-installed
              components. Add entries here for other external pods, or for a
              Kix workload whose outbound traffic depends on its configuration
              when the package's error or option description asks for one (such
              as `infisical-operator` `address` or `coredns` `servers`). The
              "Network policy" page of the Kix docs explains them.
            '';
          };
        };
      }
    );
    default = { };
    description = ''
      Automatic network policy generation from the cluster's dependency
      graph. Kix finds the policy enforcer from the instance claiming
      `"network-policy-enforcer"` in `meta.roles`: `packages.experimental.cilium`
      (which emits `CiliumNetworkPolicy` objects), or a flavor's
      `platform-network-policy` import (which emits standard `NetworkPolicy`
      objects on `gke`, `gke-autopilot`, and `eks` with
      `cluster.flavor.eks.networkPolicy = "vpc-cni"`). You do not need to wire
      `deps`, though evaluation fails if `enable = true` and no enforcer is
      active. When Cilium is the enforcer, every generated policy depends on the
      `cilium` instance so Kix waits for Cilium and its CRDs before applying
      policies. When the cluster environment
      already runs Cilium, a flavor or cluster module sets
      `cluster.roles.cni.binding = "shadowable"` and declares a
      `platform-cilium` import, and the `cilium` instance configures or uses
      that Cilium instead of installing a new one. The "Network policy"
      page of the Kix docs explains how Kix derives the policies.
    '';
  };

  config = lib.mkMerge [
    {
      networkPolicyEnforcer = {
        outFor = packageEnforcerFor;
        inherit policyKindsFor;
      };
    }
    (lib.mkIf cfg.enable {
      hooks.workloadInterceptors.netpol =
        ctx:
        let
          workloadResult = derive.workloadPolicies {
            inherit (ctx)
              emit
              instanceName
              namespaceName
              workloadInput
              workloadKind
              hostNetwork
              edges
              ;
            wSelector = ctx.selector;
            inherit enforced;
            networkPolicyEnforcer = enforcerFor ctx.cluster { inherit (ctx) instanceName namespaceName; };
            inherit inScope;
            packageIntents =
              (interface.checkNetworkMeta "${ctx.namespaceName}/${ctx.instanceName}" (
                ctx.packageMeta.network or { }
              )).intents or { };
            defaultDenyNamespaces = defaultDenyNamespacesOf ctx.cluster;
            cloudIdentityEgress = ctx.cloudIdentityEgress or [ ];
          };
        in
        {
          requires = workloadResult.policies;
          resources = workloadResult.policies;
        };

      hooks.instanceProcessors.netpol =
        ctx:
        let
          instanceResult = derive.processInstance {
            inherit (ctx)
              emit
              instanceName
              namespaceName
              allPartResources
              packageMeta
              ;
            inherit enforced inScope;
            defaultDenyNamespaces = defaultDenyNamespacesOf ctx.cluster;
            networkPolicyEnforcer = enforcerFor ctx.cluster { inherit (ctx) instanceName namespaceName; };
          };
        in
        {
          resources = instanceResult.policies;
          warnings = ownWarnings instanceResult.warnings;
        };

      hooks.clusterProcessors.netpol =
        ctx:
        let
          provider = enforcerProviderOf ctx.cluster;

          defaultDenyNamespaces = defaultDenyNamespacesOf ctx.cluster;
          enforcerOut = enforcerFor ctx.cluster { };

          unknownScopeNamespaces = builtins.filter (n: !(builtins.elem n ctx.realNsNames)) (
            if cfg.namespaces == null then [ ] else cfg.namespaces
          );
          unscopedIntents = lib.optionals (cfg.namespaces != null) (
            builtins.attrNames (
              lib.filterAttrs (_: intent: intentNamespaceOf intent == null) cfg.platformIntents
            )
          );

          defaultDenyPolicies = map (
            nsName:
            derive.generateDefaultDeny {
              inherit (ctx.emit) mkResource;
              namespaceName = nsName;
              nsResource = ctx.nsResources.${nsName};
              inherit enforced;
              networkPolicyEnforcer = enforcerOut;
            }
          ) defaultDenyNamespaces;

          platformIntentPolicies = derive.materializePlatformIntents {
            inherit (ctx.emit) mkResource;
            networkConfig = cfg // {
              platformIntents = lib.filterAttrs (
                _: intent: inScope (intentNamespaceOf intent)
              ) cfg.platformIntents;
            };
            networkPolicyEnforcer = enforcerOut;
            inherit (ctx) nsResources;
          };

          consumerPolicies = derive.consumerIngressPolicies {
            inherit (ctx.emit) mkResource;
            grants = builtins.filter (grant: inScope grant.namespace) ctx.consumerIngressGrants;
            inherit (ctx) nsResources;
            inherit enforced;
            networkPolicyEnforcer = enforcerOut;
          };

          scrapePolicies =
            if enforcerOut == null then
              {
                egressPolicies = [ ];
                ingressPolicies = [ ];
                warnings = [ ];
                errors = [ ];
              }
            else
              scrape.derive {
                inherit (ctx.emit) mkResource;
                inherit (ctx) resources nsResources realNsNames;
                enforcerApi = enforcerOut.netpol;
                inherit enforced defaultDenyNamespaces inScope;
                inherit (cfg) defaultDeny;
                extraPolicies = platformIntentPolicies;
              };
        in
        {
          # This order flows into the Activation extraDeps and is
          # content-addressed into the output.
          resources =
            defaultDenyPolicies
            ++ platformIntentPolicies
            ++ scrapePolicies.egressPolicies
            ++ scrapePolicies.ingressPolicies
            ++ consumerPolicies;
          warnings = ownWarnings scrapePolicies.warnings;
          checks = [
            (
              if provider == null then
                fail {
                  clusterOption = "networkPolicy.enable";
                  message = "`networkPolicy.enable = true` but no instance declares `meta.roles = [\"network-policy-enforcer\"]`.";
                  fix = if cniExclusive then exclusiveCniFix else ciliumFix;
                }
              else
                null
            )
            (
              if scrapePolicies.errors == [ ] then
                null
              else
                fail {
                  clusterOption = "networkPolicy.defaultDeny";
                  message =
                    "networkPolicy.defaultDeny is on, and Kix cannot derive these scrape paths:\n"
                    + lib.concatMapStringsSep "\n" (e: "- ${e}") scrapePolicies.errors;
                }
            )
            (
              if enforcerOut == null then
                null
              else
                interface.validateEnforcerInterface {
                  enforcerNetpol = enforcerOut.netpol or { };
                  enforcerName = "${provider.ns}/${provider.inst}";
                }
            )
            (
              if unknownScopeNamespaces == [ ] then
                null
              else
                let
                  unknownList = lib.concatMapStringsSep ", " (n: "`${n}`") unknownScopeNamespaces;
                  singleUnknown = builtins.length unknownScopeNamespaces == 1;
                in
                fail {
                  clusterOption = "networkPolicy.namespaces";
                  message = "`networkPolicy.namespaces` lists ${unknownList}, which ${
                    if singleUnknown then "is not a namespace" else "are not namespaces"
                  } in this cluster.";
                  fix = "Correct ${
                    if singleUnknown then "its" else "their"
                  } spelling, remove ${unknownList} from `networkPolicy.namespaces`, or declare ${
                    if singleUnknown then "the namespace" else "each namespace"
                  } under `namespaces` or `instances`.";
                }
            )
            (
              if unscopedIntents == [ ] then
                null
              else
                let
                  singleIntent = builtins.length unscopedIntents == 1;
                in
                fail {
                  clusterOption = "networkPolicy.namespaces";
                  message = "${
                    if singleIntent then
                      "`networkPolicy.platformIntents.${builtins.head unscopedIntents}` does"
                    else
                      "`networkPolicy.platformIntents` entries ${
                        lib.concatMapStringsSep ", " (n: "`${n}`") unscopedIntents
                      } do"
                  } not target a single namespace (`targetNamespace` when `scope = \"clusterwide\"`, or `namespace` otherwise), so ${
                    if singleIntent then "it" else "they"
                  } would select pods outside `networkPolicy.namespaces`.";
                  fix = "Set `targetNamespace` on ${
                    if singleIntent then "a clusterwide intent" else "each clusterwide intent"
                  } (or `namespace` on a namespaced intent), or remove `networkPolicy.namespaces`.";
                }
            )
          ];
        };
    })
  ];
}
