# Validate `cluster.factBehavior`. Its entries override CRD declarations and
# cover custom resources without typed builders. A key must be "group/Kind",
# because different API groups can define the same kind. Every entry is
# checked, even when the cluster has no resource of that kind.
{ lib, k8s }:

let
  inherit (import ../../core/error.nix { inherit lib; }) fail;
in
# The value of `cluster.factBehavior`.
overrides:
builtins.foldl' (
  acc: key:
  let
    _shape =
      if !(lib.hasInfix "/" key) then
        fail {
          clusterOption = "cluster.factBehavior";
          message = "cluster.factBehavior key '${key}' must be \"group/Kind\", because bare kinds collide across API groups.";
          fix = "Write the key as, for example, \"stackgres.io/SGCluster\".";
        }
      else
        null;
  in
  builtins.seq _shape (
    builtins.seq (k8s.facts.validateBehavior fail "cluster.factBehavior" key overrides.${key}) acc
  )
) null (builtins.attrNames overrides)
