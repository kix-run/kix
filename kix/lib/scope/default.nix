# Assemble the `scope` a package's `build` receives (`mkScope`): its names, the
# labels from `labels.nix`, the checks from `validators.nix`, and the builders
# from `builders.nix`, plus the `forNamespace` and `forService` subscopes.
#
# `mkScope` builds one `fail` that names the home instance and its package, and
# passes it to the builders and validators, so every error a builder raises
# names the instance, even from a `forNamespace` subscope. `mkScopeWithEmit`
# also returns the hook emitters of the same instance, which stay out of the
# scope a package sees. `eval/import.nix` builds the scope of an import from
# the names `mkScope` defines.

{
  lib,
  k8s,
  rbac,
  crd,
  helpers,
  helm ? { },
}:

let
  inherit (helpers) collectTypedAttrs;

  labelsMod = import ./labels.nix;
  validatorsMod = import ./validators.nix { inherit lib; };
  buildersMod = import ./builders.nix { inherit lib k8s; };
  errors = import ../core/error.nix { inherit lib; };
  registry = import ../rules/registry.nix { inherit lib; };

  emptyEdgeAnalysis = {
    edgesFor = _: {
      edges = [ ];
      dnsEdges = [ ];
      warnings = [ ];
    };
    dnsRoot = null;
    serviceRegistry = { };
    serviceRefRegistry = { };
    serviceIndex = { };
    isServiceRef = _: false;
  };
in

rec {
  # Return the scope a package receives.
  mkScope = args: (mkScopeWithEmit args).scope;

  # Return the scope a package receives (`scope`) and the hook emitters of
  # the same instance (`emitFor`, a hook name to the builders it receives as
  # `ctx.emit`). The emitters stay out of the scope, so a package cannot
  # build an object that names a hook in `kix.run/derived-by`.
  mkScopeWithEmit =
    {
      instanceName,
      namespaceName,
      namespaceResource,
      # Namespace the instance lives in. `forNamespace` changes
      # `namespaceName` and keeps this, so a resource built into another
      # namespace still records this instance as its builder.
      homeNamespaceName ? namespaceName,
      # Id of the package the instance runs (`core/package.nix`, `idOf`),
      # or null for a package outside Kix's own set.
      packageId ? null,
      namespaces ? { },
      clusterLabels ? { },
      labelStyle ? "kix",
      selectorLabelsOverride ? null,
      # The instance's `selectors` option: the exact selector of single
      # workloads, keyed by `"<Kind>/<name>"`.
      workloadSelectors ? { },
      clusterDomain,
      capabilities ? { },
      networkPolicyEnforcer ? null,
      # The DNS endpoints of the cluster's `dns` role provider
      # (`core/dns-peers.nix`).
      dnsPeers ? (import ../core/dns-peers.nix { inherit lib; }).defaultDnsPeers,
      peekedPackageMeta ? { },
      workloadInterceptors ? [ ],
      # Resolved availability for this instance from `core/availability.nix`.
      availability ? {
        level = "none";
        ceiling = null;
        warnings = [ ];
      },
      factBehaviorOverrides ? { },
      edgeAnalysis ? emptyEdgeAnalysis,
      programs ? [ ],
      clusterCtx ? {
        config = { };
        findRoleProvider = _: null;
      },
    }:
    let
      scopeLabels = labelsMod.mkScopeLabels {
        inherit instanceName labelStyle selectorLabelsOverride;
      };
      inherit (scopeLabels) selectorLabels instanceLabels labels;

      # Policy directions enforced by the cluster (`{ ingress; egress; }`), or
      # null when no enforcer is active. Generating a policy section for an
      # unenforced direction would isolate pods in a direction that default deny
      # leaves open.
      networkPolicyEnforced =
        if networkPolicyEnforcer == null then null else clusterCtx.config.networkPolicy.enforced;

      # Whether a policy limits pods to the hosts that a package names outside
      # the cluster. `kix.operandPolicy` reads it.
      networkPolicyNamedHosts = clusterCtx.config.networkPolicy.namedHosts;

      # Return whether a cluster role is "provided", "absent", or "unknown".
      # `findRoleProvider` only inspects package `meta`, so this check stays lazy.
      roleStatus =
        role:
        let
          binding = clusterCtx.config.cluster.roles.${role}.binding or null;
          provider = (clusterCtx.findRoleProvider or (_: null)) role;
        in
        if provider != null then
          "provided"
        else if binding == "shadowable" || binding == "exclusive" then
          "provided"
        else if binding == "absent" then
          "absent"
        else
          "unknown";

      # Stop evaluation with an error for a person to fix, naming this
      # instance and its package (`core/error.nix`). A scope from
      # `forNamespace` names the same instance, because the instance that
      # raised the error lives in `homeNamespaceName`.
      fail = errors.failFor {
        instance = "${homeNamespaceName}/${instanceName}";
        package = packageId;
        ruleProblem = registry.ruleProblem { };
      };

      validators = validatorsMod.mkValidators {
        inherit
          namespaceName
          fail
          capabilities
          roleStatus
          ;
        roleProvider = clusterCtx.findRoleProvider or (_: null);
      };

      # Return the arguments of this instance's scope in namespace `nsName`.
      argsInNamespace =
        nsName:
        let
          nsRes =
            namespaces.${nsName} or (fail {
              message = "scope.forNamespace requested namespace '${nsName}', which does not exist in this cluster. Declared namespaces: ${builtins.concatStringsSep ", " (builtins.attrNames namespaces)}.";
              fix = "Check this instance's config for a misspelled namespace name, or declare the namespace in the cluster definition:\n  namespaces.${nsName} = { };";
            });
        in
        {
          inherit
            instanceName
            homeNamespaceName
            packageId
            namespaces
            clusterLabels
            labelStyle
            clusterDomain
            capabilities
            networkPolicyEnforcer
            peekedPackageMeta
            workloadInterceptors
            clusterCtx
            availability
            programs
            ;
          # Clear `dnsRoot` so resources emitted into another namespace do not
          # inherit DNS readiness ordering from the caller's scope.
          edgeAnalysis = edgeAnalysis // {
            dnsRoot = null;
          };
          namespaceName = nsName;
          namespaceResource = nsRes;
        };

      builders = buildersMod.mkBuilders {
        emitInNamespace = nsName: (mkScopeWithEmit (argsInNamespace nsName)).emitFor;
        inherit
          instanceName
          namespaceName
          homeNamespaceName
          namespaceResource
          clusterLabels
          clusterDomain
          instanceLabels
          selectorLabels
          workloadSelectors
          validators
          edgeAnalysis
          programs
          workloadInterceptors
          peekedPackageMeta
          clusterCtx
          availability
          factBehaviorOverrides
          scopeObj
          fail
          ;
        builtBy = "${homeNamespaceName}/${instanceName}";
      };

      inherit (builders)
        scopeMkResource
        scopeMkClusterResource
        emitFor
        mkWorkload
        mkJob
        mkCronJob
        mkHelmWorkload
        createdPods
        claim
        mkOptional
        mkWebhookService
        mkCRD
        mkCRDRef
        mkCR
        mkSecret
        mkSecretRef
        mkServiceRef
        ;

      scopeObj = {
        inherit
          instanceName
          namespaceName
          selectorLabels
          labels
          labelStyle
          namespaces
          mkOptional
          networkPolicyEnforcer
          networkPolicyEnforced
          networkPolicyNamedHosts
          dnsPeers
          ;
        namespace = namespaceResource;

        mkResource = scopeMkResource;

        # Stop evaluation with an error for a person to fix, naming this
        # instance and its package. Takes what `kix.fail` takes.
        inherit fail;

        # Check that the cluster serves `metrics.k8s.io` for `subject`, and
        # return a list of warnings. A package whose workloads read the
        # metrics API without an HPA returns the list from its `warnings`.
        requireMetricsApi = validators.requireMetricsApi;

        # Check an `accept` list for `importChart`, which holds entries for
        # objects it does not build. Not part of the package-authoring API.
        _checkAccept = builders.checkAccept;

        # Attach the ordering and endpoint-fact string context of `prerequisites`
        # (resources the consumer must also wait for) to `value`.
        augmentEdge =
          prerequisites: value:
          let
            extraCtx = builtins.foldl' (
              acc: p:
              acc
              // (if builtins.isAttrs p && p ? outPath then builtins.getContext "${p}" else { })
              // (builtins.foldl' (a: fc: a // fc) { } (builtins.attrValues (p.factTokens or { })))
            ) { } prerequisites;
          in
          builtins.appendContext (toString value) extraCtx;

        augmentAllEdges =
          prerequisites: outAttrs:
          lib.mapAttrs (
            _: v: if builtins.isString v then scopeObj.augmentEdge prerequisites v else v
          ) outAttrs;

        # Re-export `dep.out` with the string context of `prerequisites` (additional
        # resources the consumer must wait for) attached to every string value.
        # Also include any ServiceRef markers from `dep.raw` so network policy
        # analysis sees the target Service on the re-exporting package.
        forwardEdges =
          dep: prerequisites:
          let
            augmented = scopeObj.augmentAllEdges prerequisites (dep.out or { });
            depRaw = dep.raw or { };
            typed = builtins.filter (v: (v._type or "") == "k8s-resource") (
              collectTypedAttrs {
                excludeKeys = [
                  "root"
                  "meta"
                ];
              } depRaw
            );
            markers = builtins.filter edgeAnalysis.isServiceRef typed;
            markerMap = builtins.listToAttrs (
              map (m: {
                inherit (m) name;
                value = m;
              }) markers
            );
          in
          augmented // markerMap;

        forService =
          dep:
          let
            depNs =
              dep._meta.namespaceName or (fail {
                message = "scope.forService: the dependency does not declare its namespace (_meta.namespaceName is missing).";
                fix = "Use scope.forNamespace with the namespace name instead.";
              });
          in
          scopeObj.forNamespace depNs;

        forNamespace = nsName: mkScope (argsInNamespace nsName);

        mkClusterResource = scopeMkClusterResource;

        inherit rbac helm;

        mkDeployment = mkWorkload "apps/v1" "Deployment";
        mkStatefulSet = mkWorkload "apps/v1" "StatefulSet";
        mkDaemonSet = mkWorkload "apps/v1" "DaemonSet";
        inherit mkJob mkCronJob mkHelmWorkload;

        # Declare the controls of pods the instance creates at runtime, which
        # Kix never renders, such as an operator's pods.
        inherit createdPods;

        # Declare a thing outside Kubernetes that only one instance manages.
        inherit claim;

        inherit
          crd
          mkCRD
          mkCRDRef
          mkCR
          mkSecret
          mkSecretRef
          mkServiceRef
          mkWebhookService
          ;
      };
    in
    {
      scope = scopeObj;
      inherit emitFor;
    };
}
