# Tests for the check that every rule a scorecard override names exists in
# `scorecard.rules` or in the built-in `kix.rules` (`eval/cluster.nix`).

{
  lib,
  k8s,
  baseInstances,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };
  evalCaught = helpers.loadCaught ../../eval {
    inherit lib k8s;
    self = ../../../..;
  };
  # The ids of the failed assertions of a cluster with `ruleOverrides`.
  failedIds =
    ruleOverrides:
    map (a: a.id or null)
      (evalCaught.buildCluster {
        name = "test";
        modules = [
          baseInstances
          {
            scorecard = {
              enable = true;
              rules.cat.r = {
                description = "a rule that reports nothing";
                level = "manifest";
                severity = "warning";
                check = _: [ ];
              };
              inherit ruleOverrides;
            };
          }
        ];
      }).diagnostics.failedAssertions;
  refused = ruleOverrides: builtins.elem "K7580" (failedIds ruleOverrides);
in
{
  # A rule of the cluster's own set, or a built-in rule the cluster did not
  # select, may be overridden.
  scorecard-overrides-known-rules-pass =
    let
      ids = failedIds {
        byRule."cat.r".enabled = false;
        byRule."reliability.boundedResources".enabled = false;
        byNamespace.appns."reliability.*".severity = "info";
        byOwner."team-*"."cat.r".severity = "info";
      };
    in
    !(builtins.elem "K7580" ids) || throw "failed: ${builtins.toJSON ids}";

  # An unknown rule name under byRule, byNamespace or byOwner fails.
  scorecard-overrides-unknown-rule-refused =
    refused { byRule."reliability.hasResourceLimits".enabled = false; }
    && refused { byNamespace.appns."reliability.noSuchRule".severity = "info"; }
    && refused { byOwner.team."nosuch.*".severity = "info"; }
    || throw "an unknown rule passed";
}
