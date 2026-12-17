# Collect the names marked with `kix.untrackedRef`, for the cross-resource
# checks and the scorecard's cluster rules. Read them before the manifest
# list loses its string context.
#
# Entries are keyed by the referring resource's namespace so that an
# exemption does not apply across namespaces. Each value is
# `{ creatorNamed; }`, true only when every reference to that key names its
# creator: with `kind` and `by` (`markers.hasCreator`), or with
# `by = "self"` when exactly one resource in the cluster carries a self
# reference to that name. A self reference that reaches a second resource,
# such as a consumer mounting the name from the creator's `out`, says
# nothing about which of them creates the object. The count is cluster-wide
# because such a consumer in another namespace would be the only carrier in
# its own namespace.
{ lib, k8s }:

let
  inherit (import ../../core/util.nix { inherit lib; }) plain namespaceOf;

  markersOf =
    s: builtins.filter k8s.markers.isUntrackedRefPath (builtins.attrNames (builtins.getContext s));
  walk =
    v:
    if builtins.isString v then
      (
        let
          ms = markersOf v;
        in
        if ms != [ ] then
          [
            {
              name = builtins.unsafeDiscardStringContext v;
              markers = ms;
            }
          ]
        else
          [ ]
      )
    # rawManifest is JSON-shaped: sealing goes through builtins.toFile,
    # which refuses derivation references, so no self-referential
    # derivation attrset can be here.
    else if builtins.isAttrs v then
      builtins.concatMap walk (builtins.attrValues v)
    else if builtins.isList v then
      builtins.concatMap walk v
    else
      [ ];
  # Attribute names may not carry context; the namespace value does.
  nsOf = r: plain (namespaceOf r.rawManifest);
in
# Every resource of the cluster, with string context.
allResources:
let
  refsByResource = map (r: {
    ns = nsOf r;
    refs = walk r.rawManifest;
  }) allResources;
  # Self-reference name -> number of resources carrying it.
  selfCarriers = builtins.foldl' (acc: name: acc // { ${name} = (acc.${name} or 0) + 1; }) { } (
    builtins.concatMap (
      rr:
      lib.unique (
        builtins.concatMap (
          ref:
          map (p: (k8s.markers.readMarker p).name) (builtins.filter k8s.markers.isSelfCreated ref.markers)
        ) rr.refs
      )
    ) refsByResource
  );
  namesCreator =
    p:
    k8s.markers.hasCreator p
    || (k8s.markers.isSelfCreated p && selfCarriers.${(k8s.markers.readMarker p).name} == 1);
in
builtins.foldl'
  (
    acc: e:
    acc
    // {
      ${e.key}.creatorNamed = e.creatorNamed && (acc.${e.key}.creatorNamed or true);
    }
  )
  { }
  (
    builtins.concatMap (
      rr:
      map (ref: {
        key = "${rr.ns}/${ref.name}";
        creatorNamed = builtins.all namesCreator ref.markers;
      }) rr.refs
    ) refsByResource
  )
