# Derive network policies from the edges edge analysis found, per workload,
# per instance, and for the cluster. Each policy is built through the
# enforcer's `out.netpol` (`interface.nix`).

{ lib }:

let
  inherit (import ../../core/error.nix { inherit lib; }) fail;
  kixAnnotations = import ../../core/annotations.nix;
  kixKeys = kixAnnotations.keys;
  core = import ../../core/default.nix { inherit lib; };
  inherit (import ../../core/util.nix { inherit lib; }) groupOf;

  inherit
    (import ../../eval/edges.nix {
      inherit lib;
      k8s = core;
    })
    isWorkload
    getWorkloadSelector
    isService
    ;
  inherit (import ../../core/markers.nix { inherit lib; }) isProvidedLoadBalancerClass;
  inherit (import ../../core/pod-spec.nix { inherit lib; }) podSpecOf podTemplateOf serviceAccountOf;
  inherit (import ./interface.nix { inherit lib; }) checkEntities checkIntentEntities;

  # Return whether Kix may write an ingress policy over the target of
  # `edge`. The target's namespace must be in scope (`inScope`). Then Kix
  # deploys the target pods, or a default deny in their namespace already
  # isolates them, so an allow rule only restores the caller's path. An
  # edge to an import elsewhere, such as a platform's pods in kube-system on
  # a cloud flavour, gets none, because the policy would isolate pods Kix
  # does not deploy.
  writesIngressOver =
    { inScope, defaultDenyNamespaces }:
    edge:
    inScope edge.targetNamespace
    && ((edge.targetDeployed or true) || builtins.elem edge.targetNamespace defaultDenyNamespaces);

  # Return the start of a policy's name for an instance. A policy written
  # in another namespace than the instance's starts with the instance's
  # namespace, so two instances of one name in two namespaces that call the
  # same target get two policies.
  namePrefix =
    qualified: namespaceName: instanceName:
    if qualified then "${namespaceName}-${instanceName}" else instanceName;
in
{
  workloadPolicies =
    {
      emit,
      instanceName,
      namespaceName,
      workloadInput,
      workloadKind,
      wSelector,
      hostNetwork,
      edges,
      enforced,
      packageIntents ? { },
      # Credential egress of the pod's cloud identity, as intent rules.
      cloudIdentityEgress ? [ ],
      # The namespaces with `<namespace>-default-deny` (module.nix).
      defaultDenyNamespaces ? [ ],
      # Whether Kix writes policy for the pods in a namespace (module.nix).
      inScope ? _: true,
      networkPolicyEnforcer ? null,
    }:
    let
      policies =
        if networkPolicyEnforcer == null || hostNetwork then
          [ ]
        else
          let
            enforcerApi = networkPolicyEnforcer.netpol;

            intentRules =
              if packageIntents != { } then
                enforcerApi.translateIntentRules {
                  intents = checkIntentEntities "${namespaceName}/${instanceName}: meta.network.intents" packageIntents;
                }
              else
                {
                  egressRules = [ ];
                  ingressRules = [ ];
                };

            serviceRules = map (
              edge:
              enforcerApi.mkServiceEgressRule {
                selector = edge.targetSelector;
                namespace = edge.targetNamespace;
                sourceNamespace = namespaceName;
                ports = edge.ports;
              }
            ) edges;

            identityRules =
              if cloudIdentityEgress == [ ] then
                [ ]
              else
                (enforcerApi.translateIntentRules {
                  intents.cloudIdentity.egress = cloudIdentityEgress;
                }).egressRules;

            selfRules = enforcerApi.mkSelfRules { selector = wSelector; };
            selfEgress = lib.optional (workloadKind == "StatefulSet") (builtins.head selfRules.egress);

            # Two sources can ask for the same rule, such as a package's
            # `world` intent on 443 and its cloud identity's credential egress,
            # so identical rules are written once.
            egressRules = lib.unique (
              [
                enforcerApi.dnsEgressRule
              ]
              ++ serviceRules
              ++ selfEgress
              ++ intentRules.egressRules
              ++ identityRules
            );

            selfIngress = lib.optional (workloadKind == "StatefulSet") (builtins.head selfRules.ingress);

            ingressRules = lib.unique (selfIngress ++ intentRules.ingressRules);

            wName = workloadInput.name or (fail "workloadPolicies: workloadInput.name is required");

            # Edges from ServiceRef markers or indirect references have
            # `service = null`. When a backing Service resource exists,
            # store-path context still orders the policy after it.
            serviceDeps = builtins.filter (s: s != null) (map (e: e.service) edges);

            egressPolicy =
              if !enforced.egress then
                null
              else
                enforcerApi.mkPolicy {
                  mkResource = emit.mkResource;
                  selector = wSelector;
                  egress = egressRules;
                  extraArgs = {
                    name = "${instanceName}-${lib.toLower workloadKind}-${wName}-egress";
                    extraDeps = serviceDeps;
                  };
                };

            ingressPolicy =
              if !enforced.ingress || ingressRules == [ ] then
                null
              else
                enforcerApi.mkPolicy {
                  mkResource = emit.mkResource;
                  selector = wSelector;
                  ingress = ingressRules;
                  extraArgs = {
                    name = "${instanceName}-${lib.toLower workloadKind}-${wName}-ingress";
                    extraDeps = [ ];
                  };
                };

            callerIngressPolicies =
              if !enforced.ingress then
                [ ]
              else
                map (
                  edge:
                  let
                    targetEmit = emit.inNamespace edge.targetNamespace;
                    ingressRule = enforcerApi.mkCallerIngressRule {
                      callerSelector = wSelector;
                      callerNamespace = namespaceName;
                      ports = edge.ports;
                    };
                  in
                  enforcerApi.mkPolicy {
                    mkResource = targetEmit.mkResource;
                    selector = edge.targetSelector;
                    ingress = [ ingressRule ];
                    extraArgs = {
                      name = "${
                        namePrefix (edge.targetNamespace != namespaceName) namespaceName instanceName
                      }-${lib.toLower workloadKind}-${wName}-to-${edge.name}-ingress";
                      labels = {
                        ${kixKeys.policyType} = "caller-ingress";
                      };
                      extraDeps = lib.optional (edge.service != null) edge.service;
                    };
                  }
                ) (builtins.filter (writesIngressOver { inherit inScope defaultDenyNamespaces; }) edges);

          in
          builtins.filter (c: c != null) (
            lib.optionals (inScope namespaceName) [
              egressPolicy
              ingressPolicy
            ]
            ++ callerIngressPolicies
          );

    in
    {
      inherit policies;
    };

  processInstance =
    {
      emit,
      instanceName,
      namespaceName,
      allPartResources,
      enforced,
      packageMeta,
      defaultDenyNamespaces ? [ ],
      inScope ? _: true,
      networkPolicyEnforcer ? null,
    }:
    let
      # Keep lazy because the enforcer instance itself has
      # `networkPolicyEnforcer = null` while still running warning checks.
      enforcerApi = networkPolicyEnforcer.netpol;

      workloads = builtins.filter isWorkload allPartResources;

      hostNetworkWorkloads = builtins.filter (
        w: (podSpecOf w.rawManifest).hostNetwork or false
      ) workloads;

      bindings = builtins.filter (
        r:
        builtins.elem (r.kind or "") [
          "RoleBinding"
          "ClusterRoleBinding"
        ]
      ) allPartResources;

      boundSAKeys = builtins.concatMap (
        b:
        let
          subjects = b.rawManifest.subjects or [ ];
          bindingNs = b.rawManifest.metadata.namespace or null;
        in
        builtins.filter (k: k != null) (
          map (
            s:
            if (s.kind or "") == "ServiceAccount" then
              let
                ns = s.namespace or bindingNs;
                saName = s.name or null;
              in
              if ns == null || saName == null then null else "${ns}/${saName}"
            else
              null
          ) subjects
        )
      ) bindings;

      workloadNeedsApiserver =
        w:
        let
          saName = serviceAccountOf (podSpecOf w.rawManifest);
          wNs = w.rawManifest.metadata.namespace or null;
        in
        wNs != null && builtins.elem "${wNs}/${saName}" boundSAKeys;

      # A LoadBalancer Service served by a provider in the build (its class
      # comes from kix.providedLoadBalancerClass) is reached from that
      # provider's pods, which open the backend themselves, not from outside
      # the cluster.
      externalLoadBalancers = builtins.filter (
        r:
        isService r
        && (r.rawManifest.spec.type or "") == "LoadBalancer"
        && !(isProvidedLoadBalancerClass (r.rawManifest.spec.loadBalancerClass or null))
      ) allPartResources;

      # The ports of the external LoadBalancer Services whose selector
      # matches the workload's pod labels. Traffic from outside reaches the
      # pod on these ports only, so the external ingress rule names them.
      externalIngressPortsOf =
        w:
        let
          podLabels = (podTemplateOf w.rawManifest).metadata.labels or { };
          selects =
            svc:
            let
              selector = svc.rawManifest.spec.selector or { };
            in
            selector != { }
            && builtins.all (k: (podLabels.${k} or null) == selector.${k}) (builtins.attrNames selector);
        in
        lib.unique (
          builtins.concatMap (svc: svc.rawManifest.spec.ports or [ ]) (
            builtins.filter selects externalLoadBalancers
          )
        );

      apiServerSupplementPolicies =
        if !enforced.egress then
          [ ]
        else
          builtins.concatMap (
            w:
            let
              wSelector = getWorkloadSelector w;
              isHostNet = (podSpecOf w.rawManifest).hostNetwork or false;
            in
            if isHostNet || !(workloadNeedsApiserver w) then
              [ ]
            else
              [
                (enforcerApi.mkPolicy {
                  mkResource = emit.mkResource;
                  selector = wSelector;
                  egress = [ enforcerApi.apiServerEgressRule ];
                  extraArgs = {
                    name = "${instanceName}-${lib.toLower w.kind}-${w.name}-apiserver-egress";
                    labels = {
                      ${kixKeys.policyType} = "apiserver-supplement";
                    };
                    extraDeps = [ ];
                  };
                })
              ]
          ) workloads;

      externalIngressSupplementPolicies =
        if !enforced.ingress || externalLoadBalancers == [ ] then
          [ ]
        else
          builtins.concatMap (
            w:
            let
              wSelector = getWorkloadSelector w;
              isHostNet = (podSpecOf w.rawManifest).hostNetwork or false;
              ports = externalIngressPortsOf w;
            in
            if isHostNet || ports == [ ] then
              [ ]
            else
              [
                (enforcerApi.mkPolicy {
                  mkResource = emit.mkResource;
                  selector = wSelector;
                  ingress = [
                    (enforcerApi.mkExternalIngressRule {
                      entities = checkEntities "${namespaceName}/${instanceName}: meta.network.externalIngressEntities" (
                        packageMeta.network.externalIngressEntities or [ "world" ]
                      );
                      inherit ports;
                    })
                  ];
                  extraArgs = {
                    name = "${instanceName}-${lib.toLower w.kind}-${w.name}-external-ingress";
                    labels = {
                      ${kixKeys.policyType} = "external-ingress-supplement";
                    };
                    extraDeps = [ ];
                  };
                })
              ]
          ) workloads;

      # For custom resources with `factBehavior.endpoint = "terminate"`, the
      # operator's operand pods dial the endpoints referenced in the CR spec.
      # Open egress on the operand pods selected by `factBehavior.podSelector`
      # and caller ingress on the targets. These policies do not depend on the
      # CR because the CR may require the network path to become Ready.
      terminatingCrs =
        if networkPolicyEnforcer == null then
          [ ]
        else
          builtins.filter (
            r:
            (r._build.kind.factBehavior.endpoint or "") == "terminate"
            && (r._build.kind.absorbedFacts or [ ]) != [ ]
          ) allPartResources;

      operandPolicies = builtins.concatMap (
        r:
        let
          beh = r._build.kind.factBehavior;
          operandSelector =
            if builtins.isFunction beh.podSelector then beh.podSelector r.rawManifest else beh.podSelector;
          crNamespace = core.nsOf r;
          # `podNamespace` names where the operand pods run when that is not
          # the custom resource's namespace (a controller in its own
          # namespace serving every namespace, or a cluster-scoped kind).
          operandNamespace =
            if !(beh ? podNamespace) then
              crNamespace
            else if builtins.isFunction beh.podNamespace then
              beh.podNamespace r.rawManifest
            else
              beh.podNamespace;
          # A policy placed in another namespace carries this instance's
          # namespace in its name, so two instances of one name in different
          # namespaces do not collide there.
          policyPrefix = namePrefix (operandNamespace != namespaceName) namespaceName instanceName;

          # The custom resource as `kix.run/operand-of` names it, in the
          # four-part form when the policy is in another namespace.
          operandOfText =
            let
              nsPart = lib.optionalString (crNamespace != operandNamespace) "${crNamespace}/";
            in
            "${groupOf (r.rawManifest.apiVersion or "")}/${r.kind}/${nsPart}${r.name}";

          crEdges = map (f: {
            inherit (f.payload) name ports;
            targetSelector = f.payload.selector;
            targetNamespace = f.payload.namespace;
            targetDeployed = !(f.payload.imported or false);
          }) r._build.kind.absorbedFacts;

          egressPolicy =
            if !enforced.egress || !(inScope operandNamespace) then
              [ ]
            else
              [
                (enforcerApi.mkPolicy {
                  mkResource =
                    if operandNamespace == namespaceName then
                      emit.mkResource
                    else
                      (emit.inNamespace operandNamespace).mkResource;
                  selector = operandSelector;
                  egress = [
                    enforcerApi.dnsEgressRule
                  ]
                  ++ map (
                    edge:
                    enforcerApi.mkServiceEgressRule {
                      selector = edge.targetSelector;
                      namespace = edge.targetNamespace;
                      sourceNamespace = operandNamespace;
                      ports = edge.ports;
                    }
                  ) crEdges;
                  extraArgs = {
                    name = "${policyPrefix}-${lib.toLower r.kind}-${r.name}-egress";
                    labels = {
                      ${kixKeys.policyType} = "cr-operand";
                    };
                    # Name the custom resource the pods run for. Kix then
                    # applies this policy before the custom resource and
                    # deletes it after the custom resource is gone.
                    annotations = lib.optionalAttrs (crNamespace != "_cluster_") {
                      ${kixKeys.operandOf} = operandOfText;
                    };
                    extraDeps = [ ];
                  };
                })
              ];

          callerIngressPolicies =
            if !enforced.ingress then
              [ ]
            else
              map (
                edge:
                enforcerApi.mkPolicy {
                  mkResource = (emit.inNamespace edge.targetNamespace).mkResource;
                  selector = edge.targetSelector;
                  ingress = [
                    (enforcerApi.mkCallerIngressRule {
                      callerSelector = operandSelector;
                      callerNamespace = operandNamespace;
                      ports = edge.ports;
                    })
                  ];
                  extraArgs = {
                    name = "${
                      namePrefix (
                        edge.targetNamespace != namespaceName || operandNamespace != namespaceName
                      ) namespaceName instanceName
                    }-${lib.toLower r.kind}-${r.name}-to-${edge.name}-ingress";
                    labels = {
                      ${kixKeys.policyType} = "caller-ingress";
                    };
                    extraDeps = [ ];
                  };
                }
              ) (builtins.filter (writesIngressOver { inherit inScope defaultDenyNamespaces; }) crEdges);
        in
        egressPolicy ++ callerIngressPolicies
      ) terminatingCrs;

      warnings = lib.optionals (inScope namespaceName) (
        map (w: {
          rule = "library.hostNetworkUnfiltered";
          object = { inherit (w) kind name; };
          message = "${w.kind}/${w.name} uses hostNetwork, so network policy does not filter its traffic.";
          fix = "Restrict access to its ports on the node's host network.";
        }) hostNetworkWorkloads
      );

    in
    {
      policies =
        lib.optionals (inScope namespaceName) (
          apiServerSupplementPolicies ++ externalIngressSupplementPolicies
        )
        ++ operandPolicies;
      inherit warnings;
    };

  generateDefaultDeny =
    {
      # The resource constructor of the hook that builds the policy.
      mkResource,
      namespaceName,
      nsResource,
      enforced,
      networkPolicyEnforcer ? null,
    }:
    let
      enforcerApi = networkPolicyEnforcer.netpol;
    in
    enforcerApi.mkPolicy {
      inherit mkResource;
      extraArgs = {
        name = "${namespaceName}-default-deny";
        namespace = nsResource;
        labels = {
          ${kixKeys.policyType} = "default-deny";
          "app.kubernetes.io/managed-by" = "kix";
        };
        spec = enforcerApi.mkDefaultDenySpec {
          denyIngress = enforced.ingress;
          denyEgress = enforced.egress;
        };
      };
    };

  materializePlatformIntents =
    {
      # The resource constructor of the hook that builds the policies.
      mkResource,
      networkConfig,
      networkPolicyEnforcer ? null,
      nsResources,
    }:
    if
      !networkConfig.enable || networkPolicyEnforcer == null || networkConfig.platformIntents == { }
    then
      [ ]
    else
      let
        enforcerApi = networkPolicyEnforcer.netpol;
      in
      lib.mapAttrsToList (
        intentName: intent:
        let
          nsName = intent.namespace or null;
          namespaceResource =
            if nsName != null && builtins.hasAttr nsName nsResources then nsResources.${nsName} else null;
        in
        enforcerApi.materializePlatformIntent {
          intent =
            (checkIntentEntities "networkPolicy.platformIntents.${intentName}" { single = intent; }).single
            // {
              name = intentName;
            };
          # Platform intents target pods outside any Kix scope and use the
          # hook's core constructor, which does not add scope labels. Add
          # `managed-by = "kix"` here because cross-resource checks, garbage
          # collection, and health checks require it.
          mkResource =
            args:
            mkResource (
              args
              // {
                labels = (args.labels or { }) // {
                  "app.kubernetes.io/managed-by" = "kix";
                };
              }
            );
          inherit namespaceResource;
          inherit (core) clusterScoped;
        }
      ) networkConfig.platformIntents;

  # Return one ingress policy for each service a platform cluster grants a
  # consumer. Each grant (`eval/consumers.nix`) gives the policy's `name`,
  # `namespace`, and `labels`, the Service's pod `selector` and `ports`,
  # and the `namespaceLabels` every consumer namespace carries.
  consumerIngressPolicies =
    {
      mkResource,
      grants,
      nsResources,
      enforced,
      networkPolicyEnforcer ? null,
    }:
    if networkPolicyEnforcer == null || !enforced.ingress then
      [ ]
    else
      let
        enforcerApi = networkPolicyEnforcer.netpol;
      in
      map (
        grant:
        enforcerApi.mkPolicy {
          inherit mkResource;
          inherit (grant) selector;
          ingress = [
            (enforcerApi.mkNamespaceIngressRule {
              inherit (grant) namespaceLabels ports;
            })
          ];
          extraArgs = {
            inherit (grant) name;
            namespace = nsResources.${grant.namespace};
            labels = grant.labels // {
              "app.kubernetes.io/managed-by" = "kix";
            };
          };
        }
      ) grants;
}
