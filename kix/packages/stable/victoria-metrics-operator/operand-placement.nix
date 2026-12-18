# Spread and disruption budget for the pods the VictoriaMetrics operator
# renders, shared by victoria-metrics-cluster, -agent, and -alert.
#
# Kix derives topology spread, a PodDisruptionBudget, and a Deployment's
# rollout strategy only for workloads it renders. The operator renders these
# pods, so each CR carries the same fields the derivation would give: one
# spread constraint per failure-domain key at the instance's availability
# level, and a budget of one pod. A single replica gets neither, as a
# Kix-rendered workload does. A component whose `hpa` sets the count is
# autoscaled, and at `node` and `zone` it gets both, as a Kix-rendered
# workload without `spec.replicas` does. A component the operator runs as a Deployment
# also rolls out at `node` and `zone` without a surge pod, because the hard
# spread leaves a surge pod no node or zone to run on.
{ lib, kix }:
let
  strategyTypes = [
    "Recreate"
    "RollingUpdate"
  ];
in
rec {
  # Return the replica count of the operand part `spec` of a custom
  # resource, or null when its `hpa` sets the count.
  replicasOf = spec: if (spec.hpa or null) != null then null else spec.replicaCount or 1;

  # Return the CR spec fields that place `replicas` pods selected by
  # `selector` at `availability` across `topology`. `replicas` is null when
  # an autoscaler sets the count. `kind` is "Deployment" for a component the
  # operator runs as a Deployment.
  operandPlacement =
    {
      availability,
      topology,
      selector,
      replicas,
      kind ? null,
    }:
    let
      constraints = kix.availability.spreadConstraints {
        level = availability;
        inherit selector topology kind;
      };
    in
    lib.optionalAttrs
      (if replicas == null then kix.availability.atLeast "node" availability else replicas > 1)
      (
        {
          podDisruptionBudget.maxUnavailable = 1;
        }
        # A single-node cluster has no failure-domain key to spread over.
        // lib.optionalAttrs (constraints != [ ]) { topologySpreadConstraints = constraints; }
        // lib.optionalAttrs (kind == "Deployment" && kix.availability.atLeast "node" availability) {
          updateStrategy = "RollingUpdate";
          rollingUpdate = {
            maxSurge = 0;
            maxUnavailable = 1;
          };
        }
      );

  # Return the errors in the final placement of one operand, after the
  # user's extraSpec, as `kix.availability.operandProblems` finds them for
  # `scope.fail`. `spec` is the operand's part of the custom resource, and
  # `selector` the labels the operator puts on its pods. `kind` is
  # "Deployment" for a component the operator runs as a Deployment, whose
  # `updateStrategy` and `rollingUpdate` give its rollout.
  placementProblems =
    {
      availability,
      clusterConfig,
      selector,
      spec,
      what,
      option,
      namespace,
      kind ? null,
    }:
    kix.availability.operandProblems {
      level = availability;
      inherit what option namespace;
      replicas = replicasOf spec;
      podSpec = lib.filterAttrs (
        n: _:
        builtins.elem n [
          "topologySpreadConstraints"
          "affinity"
          "schedulerName"
        ]
      ) spec;
      podLabels = selector;
      topology = clusterConfig.cluster.topology;
      zones = clusterConfig.cluster.capabilities.availabilityZones or null;
      strategy =
        if kind != "Deployment" then
          null
        else
          {
            type =
              if builtins.elem (spec.updateStrategy or null) strategyTypes then
                spec.updateStrategy
              else
                "RollingUpdate";
            rollingUpdate = spec.rollingUpdate or { };
          };
    };
}
