# Spread and disruption budget for the pods the VictoriaMetrics operator
# renders, shared by victoria-metrics-cluster, -agent, and -alert.
#
# Kix derives topology spread, a PodDisruptionBudget, and a Deployment's
# rollout strategy only for workloads it renders. The operator renders these
# pods, so each CR carries the same fields the derivation would give: one
# spread constraint per failure-domain key at the instance's availability
# level, and a budget of one pod. A single replica gets neither, as a
# Kix-rendered workload does. A component the operator runs as a Deployment
# also rolls out at `node` and `zone` without a surge pod, because the hard
# spread leaves a surge pod no node or zone to run on.
{ lib, kix }:
{
  # Return the CR spec fields that place `replicas` pods selected by
  # `selector` at `availability` across `topology`. `kind` is "Deployment"
  # for a component the operator runs as a Deployment.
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
    lib.optionalAttrs (replicas > 1) (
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
}
