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
  failed =
    ruleOverrides:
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
  failedIds = ruleOverrides: map (a: a.id or null) (failed ruleOverrides);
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

  # The fix names the rule that replaced a removed one, and the nearest
  # name to a misspelt one, among the cluster's own rules too. For a rule
  # that became a library warning, it says that this setting cannot change
  # the warning.
  scorecard-overrides-refusal-suggests-a-name =
    let
      fixOf = ruleOverrides: (builtins.head (failed ruleOverrides)).fix;
      removed = fixOf { byRule."reliability.hasResourceLimits".enabled = false; };
      misspelt = fixOf { byRule."reliability.hasProbe".enabled = false; };
      own = fixOf { byRule."cat.rr".enabled = false; };
      unlike = fixOf { byRule."nothing.likeAnyRule".enabled = false; };
      nowWarning = fixOf { byRule."dependencies.optionalInOtherNamespace".enabled = false; };
    in
    (
      lib.hasPrefix "`reliability.hasResourceLimits` is now `reliability.boundedResources`. " removed
      && lib.hasPrefix "Did you mean `reliability.hasProbes` instead of `reliability.hasProbe`? " misspelt
      && lib.hasPrefix "Did you mean `cat.r` instead of `cat.rr`? " own
      && lib.hasPrefix "Fix any typo" unlike
      && lib.hasPrefix "`dependencies.optionalInOtherNamespace` is now the library warning `library.optionalDependencyInOtherNamespace`, which cannot be overridden here; remove this override. " nowWarning
      # The fix offers no name that this setting would refuse.
      && !(lib.hasInfix "is now `library." nowWarning)
      && refused { byRule."library.optionalDependencyInOtherNamespace".enabled = false; }
    )
    || throw "K7580 fix text: ${removed} | ${misspelt} | ${own} | ${unlike} | ${nowWarning}";
}
