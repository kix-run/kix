# Derive topology spread and PodDisruptionBudgets from availability levels.
#
# The core resolves each instance's level, its ceilings, and the cluster's
# failure domains (`cluster.topology.failureDomainKeys`). The workload
# interceptor injects topology spread constraints before sealing and marks
# the workloads it spread. The instance processor emits a
# PodDisruptionBudget for each multi-replica workload without author-placed
# spread, and warns when author-placed spread has no budget.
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

  isMultiReplica =
    kind: spec:
    builtins.elem kind spreadKinds && builtins.isInt (spec.replicas or null) && spec.replicas > 1;

  # Build topology spread constraints for a workload. Deployments include
  # `matchLabelKeys = [ "pod-template-hash" ]` so rolling updates only count
  # the active revision, whereas StatefulSets update pods in place without
  # that label.
  mkConstraints =
    kind: level: selector:
    map (c: c // lib.optionalAttrs (kind == "Deployment") { matchLabelKeys = [ "pod-template-hash" ]; })
      (
        avail.spreadConstraints {
          inherit level selector;
          topology = {
            inherit zoneKey hostKey failureDomainKeys;
          };
        }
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
    # Spread a multi-replica workload whose author placed no spread of their
    # own, and mark it so the instance processor knows the spread is derived.
    hooks.workloadInterceptors.availability =
      ctx:
      let
        spec = ctx.workloadInput.spec or { };
        derive =
          isMultiReplica ctx.workloadKind spec
          && failureDomainKeys != [ ]
          && !((spec.template.spec or { }) ? topologySpreadConstraints);
      in
      {
        podSpec = lib.optionalAttrs derive {
          topologySpreadConstraints = mkConstraints ctx.workloadKind ctx.availability.level ctx.selector;
        };
        marks.derivedSpread = derive;
      };

    hooks.instanceProcessors.availability =
      ctx:
      let
        pdbs = builtins.filter (m: (m.kind or null) == "PodDisruptionBudget") (
          map (r: r.rawManifest or { }) ctx.allPartResources
        );
        # The pod workloads that need spread: more than one replica on a
        # cluster with more than one failure domain.
        workloads =
          if failureDomainKeys == [ ] then
            [ ]
          else
            builtins.filter (r: isMultiReplica (r.rawManifest.kind or null) (r.rawManifest.spec or { })) (
              builtins.filter (r: r ? rawManifest) ctx.allPartResources
            );
        # A workload with spread constraints that the interceptor did not
        # derive has placement its author chose.
        authorPlaced =
          r:
          (r.rawManifest.spec.template.spec or { }) ? topologySpreadConstraints
          && !((ctx.marksOf r).derivedSpread or false);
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
            spec = {
              maxUnavailable = 1;
              selector.matchLabels = m.spec.selector.matchLabels;
            };
          };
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
        warnings = ownWarnings placedWarnings;
      };
  };
}
