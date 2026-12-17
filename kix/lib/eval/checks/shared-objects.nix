# Reject cluster-scoped objects rendered with the same API group, kind, and
# name by more than one active instance. `dedupeByPath` collapses identical
# copies, so the cross-resource duplicate check sees only differing ones,
# and this check also catches the identical ones.
{ lib }:

let
  inherit (import ../../core/util.nix { inherit lib; }) plain instanceLabel groupOf;
  inherit (import ../helpers.nix { inherit lib; }) instKeyOf parseInstKey;
in
{
  # The evaluated active instances, and the function that lists an
  # instance's resources.
  allInstancesList,
  collectResources,
  # Instance configs by namespace, read for `_autoInstantiatedFor`.
  mergedInstances,
}:
let
  owned = builtins.concatMap (
    inst:
    map
      (r: {
        owner = instKeyOf inst;
        m = r.rawManifest;
      })
      (
        builtins.filter (r: r ? rawManifest && (r.rawManifest.metadata.namespace or null) == null) (
          collectResources inst
        )
      )
  ) allInstancesList;
  identity =
    m:
    let
      group = groupOf (plain (m.apiVersion or ""));
    in
    "${plain (m.kind or "?")} ${plain (m.metadata.name or "?")}${
      lib.optionalString (group != "") " (${group})"
    }";
  owners = builtins.mapAttrs (_: es: lib.unique (map (e: e.owner) es)) (
    builtins.groupBy (e: identity e.m) owned
  );
  shared = lib.filterAttrs (_: os: builtins.length os > 1) owners;
in
lib.mapAttrsToList (
  id: os:
  let
    requestersOf =
      o:
      let
        inherit (parseInstKey o) ns inst;
      in
      mergedInstances.${ns}.${inst}._autoInstantiatedFor or null;
    label = o: instanceLabel o (requestersOf o);
    anyAuto = builtins.any (o: requestersOf o != null) os;
  in
  {
    assertion = false;
    message =
      "kix: cluster-scoped ${id} is rendered by ${toString (builtins.length os)} instances: ${builtins.concatStringsSep ", " (map label os)}. Kubernetes holds one object under that name, so they would apply it over each other. "
      + (
        if anyAuto then
          "Auto-instantiation places a package in each namespace that requires it. Declare the package once, under instances.<namespace>.<name>, and every consumer resolves to it."
        else
          "Keep one of these instances, or give the object a name that differs per instance."
      );
  }
) shared
