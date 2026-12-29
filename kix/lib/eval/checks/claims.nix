# Fail the build when two instances claim one thing outside Kubernetes with
# `scope.claim`, such as a user on a database server. The server has one set
# of settings for it, so they would overwrite or refuse each other.
{ lib }:

let
  inherit (import ../helpers.nix { inherit lib; }) instKeyOf;
in
# The evaluated active instances.
allInstancesList:
let
  claims = builtins.concatMap (
    inst: map (c: c // { owner = instKeyOf inst; }) (inst._claims or [ ])
  ) allInstancesList;
  agree = cs: builtins.all (c: c.value != null && c.value == (builtins.head cs).value) cs;
in
lib.mapAttrsToList
  (what: cs: {
    assertion = false;
    id = "K8890";
    message = "${toString (builtins.length cs)} instances manage ${what}: ${
      builtins.concatStringsSep ", " (map (c: c.owner) cs)
    }, and only one instance can manage it.";
    inherit (builtins.head cs) fix;
  })
  (
    lib.filterAttrs (_: cs: builtins.length cs > 1 && !(agree cs)) (builtins.groupBy (c: c.what) claims)
  )
