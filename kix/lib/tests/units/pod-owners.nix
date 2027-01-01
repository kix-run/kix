# Tests for `cluster.capabilities.podOwners = false`, a cluster that runs pods
# without their Deployment or StatefulSet: the budgets Kix derives, and its
# warning about one it cannot change.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  containerBase,
  ...
}:

let
  # A Deployment with `replicas`, and with `budget` as the package's own
  # PodDisruptionBudget unless null.
  web = replicas: budget: {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        app = scope.mkDeployment {
          name = "web";
          spec = {
            inherit replicas;
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = scope.selectorLabels;
              spec.containers = [
                (
                  {
                    name = "web";
                    image = "example/web:1";
                  }
                  // containerBase
                )
              ];
            };
          };
        };
        budget =
          if budget == null then
            null
          else
            scope.mkResource {
              apiVersion = "policy/v1";
              kind = "PodDisruptionBudget";
              name = "web";
              spec = budget // {
                selector.matchLabels = scope.selectorLabels;
              };
            };
        root = self.app;
      };
  };

  clusterWith =
    podOwners: package:
    mkCluster [
      {
        cluster.capabilities = {
          inherit podOwners;
          multiNode = true;
        };
        cluster.availability.default = "pod";
        instances.app.web = { inherit package; };
      }
    ];
in
{
  # Without owners a budget says how many must stay, and elsewhere how many
  # may go. A single replica may go, also when a budget for three is left on
  # the cluster.
  pod-owners-budget-is-a-number =
    let
      budgetOf =
        podOwners: replicas:
        removeAttrs ((byName "web" (
          ofKind "PodDisruptionBudget" (manifests (clusterWith podOwners (web replicas null)))
        )).spec or { }
        ) [ "selector" ];
      got = {
        three = budgetOf false 3;
        one = budgetOf false 1;
        threeWithOwners = budgetOf true 3;
        oneWithOwners = budgetOf true 1;
        threeUnset = budgetOf null 3;
      };
    in
    got == {
      three.minAvailable = 2;
      one.minAvailable = 0;
      threeWithOwners.maxUnavailable = 1;
      oneWithOwners = { };
      threeUnset.maxUnavailable = 1;
    }
    || throw "budgets: ${builtins.toJSON got}";

  # A package's own budget with `maxUnavailable` or a percentage would stop
  # every drain.
  pod-owners-warns-about-own-budget =
    let
      rulesOf =
        podOwners: budget:
        map (w: w.rule) (clusterWith podOwners (web 3 budget)).instances.app.web._diagnostics.warnings;
      warns =
        podOwners: budget: builtins.elem "library.disruptionBudgetWithoutOwner" (rulesOf podOwners budget);
    in
    (
      warns false { maxUnavailable = 1; }
      && warns false { minAvailable = "50%"; }
      && !(warns false { minAvailable = 1; })
      && !(warns true { maxUnavailable = 1; })
    )
    || throw "rules: ${builtins.toJSON (rulesOf false { maxUnavailable = 1; })}";
}
