# Derive topology spread and PodDisruptionBudgets from availability levels.
#
# The core resolves each instance's level, its ceilings, the cluster's
# failure domains (`cluster.topology.failureDomainKeys`), and each
# workload's `replicasPerDomain`, and it checks the results, including
# placement a package wrote itself. The workload interceptor injects
# topology spread constraints before sealing when the workload has none,
# gives a Deployment at `node` or `zone` a rollout that does not surge, and
# marks the workloads that need spread. The instance processor emits a
# PodDisruptionBudget for each of them that no budget of the instance
# covers. Below `node` it emits none for placement the package wrote, and
# warns instead.
{
  config,
  lib,
  ...
}:

let
  avail = import ../../core/availability.nix { inherit lib; };
  labelSelector = import ../../core/label-selector.nix { inherit lib; };
  inherit (import ../../core/error.nix { inherit lib; }) ownWarnings;
  inherit (import ../../core/workload-kinds.nix { inherit lib; }) spreadKinds;
  inherit (config.cluster.topology) zoneKey hostKey failureDomainKeys;

  # Return true when workload `kind` with `spec` at `level` needs spread
  # and a PodDisruptionBudget: it runs more than one replica, or it leaves
  # the count to an autoscaler at a level that limits replicas per node or
  # zone. That limit needs no replica count.
  needsSpread =
    kind: level: spec:
    let
      replicas = spec.replicas or null;
    in
    builtins.elem kind spreadKinds
    && (
      if builtins.isInt replicas then replicas > 1 else replicas == null && avail.atLeast "node" level
    );

  # Return true when a PodDisruptionBudget's non-empty selector matches the
  # workload's pod template labels.
  isCoveredBy =
    workloadManifest: pdbManifest:
    let
      selector = pdbManifest.spec.selector or { };
    in
    !labelSelector.isEmpty selector
    && labelSelector.matches selector (workloadManifest.spec.template.metadata.labels or { });
in
{
  config = {
    # Spread a workload that needs it and whose author placed no spread of
    # their own, and mark it so the instance processor knows the spread is
    # derived. A StatefulSet stops a pod before it starts its replacement,
    # so only a Deployment needs a strategy that does not surge.
    hooks.workloadInterceptors.availability =
      ctx:
      let
        kind = ctx.workloadKind;
        level = ctx.availability.level;
        spec = ctx.workloadInput.spec or { };
        spreads = needsSpread kind level spec;
        # A null `topologySpreadConstraints` is the same as none.
        derive =
          spreads
          && failureDomainKeys != [ ]
          && ((spec.template.spec or { }).topologySpreadConstraints or null) == null;
        # The core refuses placement at `node` and `zone` that lets
        # replicas share a node or zone, whoever wrote it.
        limited = spreads && failureDomainKeys != [ ] && avail.atLeast "node" level;
      in
      {
        podSpec = lib.optionalAttrs derive {
          topologySpreadConstraints = avail.spreadConstraints {
            inherit level kind;
            inherit (ctx) selector replicasPerDomain surge;
            topology = {
              inherit zoneKey hostKey failureDomainKeys;
            };
          };
        };
        spec = lib.optionalAttrs (limited && kind == "Deployment") {
          strategy = avail.noSurgeStrategy;
        };
        marks = {
          derivedSpread = derive;
          inherit spreads limited;
          # The replicas one node may hold, which a drain may evict at once.
          # At `zone` a node holds one, whatever a zone may hold.
          perNode =
            if level == "node" && ctx.replicasPerDomain != null then ctx.replicasPerDomain.count else 1;
        };
      };

    hooks.instanceProcessors.availability =
      ctx:
      let
        pdbs = builtins.filter (m: (m.kind or null) == "PodDisruptionBudget") (
          map (r: r.rawManifest or { }) ctx.allPartResources
        );
        # The pod workloads that need spread, on a cluster with more than
        # one failure domain. Where pods have no owner, also those with one
        # replica: a budget left from when there were three asks for two, and
        # would stop every drain. Theirs asks for none.
        single =
          r:
          config.cluster.capabilities.podOwners == false
          && builtins.elem (r.rawManifest.kind or null) spreadKinds
          && (r.rawManifest.spec.replicas or null) == 1;
        workloads =
          if failureDomainKeys == [ ] then
            [ ]
          else
            builtins.filter (r: (ctx.marksOf r).spreads or false || single r) ctx.allPartResources;
        # A workload below `node` with spread constraints that the
        # interceptor did not derive has placement its author chose.
        authorPlaced =
          r:
          ((r.rawManifest.spec.template.spec or { }).topologySpreadConstraints or null) != null
          && !((ctx.marksOf r).derivedSpread or false)
          && !((ctx.marksOf r).limited or false);
        uncovered = builtins.filter (r: !(builtins.any (isCoveredBy r.rawManifest) pdbs)) workloads;
        mkPdb =
          r:
          let
            m = r.rawManifest;
            ns = m.metadata.namespace or ctx.namespaceName;
            emitter = if ns == ctx.namespaceName then ctx.emit else ctx.emit.inNamespace ns;
          in
          emitter.mkResource {
            apiVersion = "policy/v1";
            kind = "PodDisruptionBudget";
            name = m.metadata.name;
            spec =
              avail.budget {
                inherit (config.cluster) capabilities;
                replicas = m.spec.replicas or null;
                maxUnavailable = (ctx.marksOf r).perNode;
              }
              // {
                selector.matchLabels = m.spec.selector.matchLabels;
              };
          };
        # Warn about a budget that stops every drain on this cluster.
        uncountable = builtins.filter (
          m: (m.spec.maxUnavailable or null) != null || builtins.isString (m.spec.minAvailable or null)
        ) (lib.optionals (config.cluster.capabilities.podOwners == false) pdbs);
        budgetWarnings = map (m: {
          rule = "library.disruptionBudgetWithoutOwner";
          message =
            "PodDisruptionBudget '${m.metadata.name}' sets `maxUnavailable` or a percentage. "
            + "Kubernetes needs the owner of its pods to count them, and on this cluster pods "
            + "have none (`cluster.capabilities.podOwners = false`), so a drain never ends. "
            + "Set `minAvailable` to a number.";
        }) uncountable;
        # Warn when author-placed spread disables PodDisruptionBudget
        # derivation and no package-supplied budget selects the workload.
        placedWarnings = map (
          r:
          let
            m = r.rawManifest;
          in
          {
            rule = "library.spreadWithoutDisruptionBudget";
            message =
              "${m.kind} '${m.metadata.name}' sets its own "
              + "topologySpreadConstraints, so the compiler derives neither spread nor a "
              + "PodDisruptionBudget for it, and no PodDisruptionBudget in this instance "
              + "selects its pods: a drain can take every replica at once. Write one, or "
              + "drop the constraints and let the availability level derive both.";
          }
        ) (builtins.filter authorPlaced uncovered);
      in
      {
        resources = map mkPdb (builtins.filter (r: !(authorPlaced r)) uncovered);
        warnings = ownWarnings (placedWarnings ++ budgetWarnings);
      };
  };
}
