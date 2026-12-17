# Fail the build when a stateful package renders a custom resource whose
# kind does not declare `holdsData`. Deploy reads the resulting
# `kix.run/holds-data` mark to decide which removals are data migrations,
# and a stateful package is where a wrong guess costs data. Only the
# package's own parts count. Policies that hooks derive and the
# PackageInstance record hold no data.
{ lib, k8s }:

let
  inherit (import ../../core/util.nix { inherit lib; }) plain groupOf;
  helpers = import ../helpers.nix { inherit lib; };
  inherit (helpers) instKeyOf;

  isStateful = inst: (inst._meta.packageMeta.lifecycle or null) == "stateful";
  ofInstance =
    inst:
    let
      owner = instKeyOf inst;
      undeclared = builtins.filter (
        r:
        r ? rawManifest
        && (r._build.kind.holdsData or null) == null
        && k8s.facts.isForeignGroup (plain r.apiVersion)
      ) (helpers.instancePartResources inst);
      byKind = builtins.groupBy (r: "${groupOf (plain r.apiVersion)}/${plain r.kind}") undeclared;
    in
    lib.mapAttrsToList (
      groupKind: rs:
      let
        kind = plain (builtins.head rs).kind;
        names = builtins.concatStringsSep ", " (map (r: plain r.rawManifest.metadata.name) rs);
        declarations = lib.unique (
          builtins.filter (d: d != null) (map (r: r._build.kind.declaredBy or null) rs)
        );
        raw = builtins.filter (r: (r._build.kind.declaredBy or null) == null) rs;
        answer = "true when deleting a ${kind} loses data (a database, a storage pool), false when it does not (monitoring, certificates, policy, configuration)";
      in
      {
        assertion = false;
        message =
          "kix: instance ${owner} has lifecycle = \"stateful\" and renders ${kind} ${names}, "
          + "but Kix does not know whether ${groupKind} objects hold data. "
          + lib.optionalString (declarations != [ ]) (
            "Set holdsData on ${builtins.concatStringsSep " and " declarations}, which declares the kind: ${answer}. "
          )
          + lib.optionalString (raw != [ ]) (
            "Kix stopped the build because no holdsData declaration covers ${
              builtins.concatStringsSep ", " (map (r: plain r.rawManifest.metadata.name) raw)
            }. "
            + "For resources rendered by a Helm chart, set kinds.${kind}.holdsData on scope.helm.importChart or kix.helmChart. "
            + "Otherwise, build custom resources with scope.mkCR from a scope.mkCRD or scope.mkCRDRef declaration for ${groupKind}. "
            + "In either case, set holdsData to ${answer}."
          );
      }
    ) byKind;
in
# The evaluated active instances.
allInstancesList: builtins.concatMap ofInstance (builtins.filter isStateful allInstancesList)
