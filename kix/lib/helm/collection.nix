# The resource collection `importChart` returns: lookups over the chart's
# wrapped objects, the DAG queries, `crds`, `replaceResource`, and `mkParts`.

{ lib }:

let
  helmDag = import ../helm-dag.nix { inherit lib; };
  helpers = import ../eval/helpers.nix { inherit lib; };
in

{
  # Return the collection of `wrappedResources`, the chart's objects in
  # render order. `replaceResource` returns a new collection with the
  # replacement applied to lookups, `mkParts`, and DAG queries.
  mkResourceCollection =
    {
      scope,
      releaseName,
      wrappedResources,
      # The chart's DAG edges between wrapped objects.
      wrappedEdges,
      # The `needs` argument of `importChart`.
      needs,
      # Return the `crds` attribute set for the effective objects.
      crdsOf,
      # The caller's `fail`, which names the instance.
      failChart,
    }:
    let
      collectionWith =
        replacements:
        let
          isReplacedKey = key: replacements ? ${key};
          isReplaced = r: isReplacedKey "${r.kind}/${r.name}";

          # The `accept` entries of chart objects the package replaced. An
          # entry does not pass to the replacement, so the scorecard reports
          # each as an unused acceptance.
          replacedAccept = builtins.concatMap (
            r:
            lib.optional (isReplaced r && (r._build.accept or [ ]) != [ ]) {
              inherit (r) kind name;
              inherit (r._build) accept;
              absent = true;
              replaced = true;
            }
          ) wrappedResources;

          effectiveResources = map (
            r:
            r
            // lib.optionalAttrs (replacedAccept != [ ]) {
              _build = (r._build or { }) // {
                acceptAbsent = (r._build.acceptAbsent or [ ]) ++ replacedAccept;
              };
            }
          ) ((builtins.filter (r: !(isReplaced r)) wrappedResources) ++ (builtins.attrValues replacements));

          # Drop edges touching a replaced resource. The caller wires the
          # replacement's `requires` directly.
          effectiveEdges = builtins.filter (e: !(isReplaced e.from) && !(isReplaced e.to)) wrappedEdges;

          effectiveDepsMap = builtins.foldl' (
            acc: edge:
            let
              key = edge.from.outPath;
              existing = acc.${key} or [ ];
            in
            acc // { ${key} = existing ++ [ edge.to ]; }
          ) { } effectiveEdges;

          effectiveDepTargetIds = lib.unique (map (e: "${e.to.kind}/${e.to.name}") effectiveEdges);

          crdBuilders = crdsOf effectiveResources;
        in
        rec {
          all = effectiveResources;

          # Return the resource matching kind and name, or fail if not found.
          get =
            kind: name:
            let
              found = find kind name;
            in
            if found == null then
              failChart {
                message = "importChart (${releaseName}): `get \"${kind}\" \"${name}\"` matched no resource rendered by the chart, so Kix stopped the build.";
                fix = "Pass the kind and name of a resource the chart renders, or call `find` when the resource is optional (`find` returns `null` if it is missing).";
              }
            else
              found;

          # Return the resource matching kind and name, or null if not found.
          find = kind: name: lib.findFirst (r: r.kind == kind && r.name == name) null effectiveResources;

          # Return all resources of the given kind.
          byKind = kind: builtins.filter (r: r.kind == kind) effectiveResources;

          workloads = builtins.filter (r: helmDag.isWorkloadKind r.kind) effectiveResources;

          # Return all resources except those in `resources`.
          excluding =
            resources:
            let
              excludePaths = map (r: r.outPath) resources;
            in
            builtins.filter (r: !(builtins.elem r.outPath excludePaths)) effectiveResources;

          attrs = builtins.listToAttrs (
            map (r: {
              name = "${lib.toLower r.kind}-${r.name}";
              value = r;
            }) effectiveResources
          );

          # Return the inferred internal dependencies for a wrapped resource.
          depsOf = resource: effectiveDepsMap.${resource.outPath} or [ ];

          edges = effectiveEdges;

          crds = crdBuilders;

          # Return a new collection with the named chart resource replaced by
          # `newResource`. Inbound DAG edges to the replaced resource are
          # dropped, while outbound dependencies remain reachable through
          # `mkParts`.
          replaceResource =
            kind: name: newResource:
            let
              key = "${kind}/${name}";
            in
            if !(builtins.any (r: r.kind == kind && r.name == name) wrappedResources) then
              failChart {
                message = "importChart (${releaseName}): `replaceResource \"${kind}\" \"${name}\"` matched no resource rendered by the chart, so Kix stopped the build.";
                fix = "Pass the kind and name of a resource the chart renders.";
              }
            else if needs ? ${key} then
              failChart {
                message = "importChart (${releaseName}): `needs.\"${key}\"` is set on `importChart`, and `replaceResource` replaces `${key}`. Kix stopped the build because `importChart` entries do not apply to a replacement resource.";
                fix = "Remove `needs.\"${key}\"` from `importChart` and pass `needs` on the replacement resource's builder call.";
              }
            else
              collectionWith (replacements // { ${key} = newResource; });

          autoRoot = helmDag.pickRoot releaseName effectiveResources;

          # Build a parts attrset where `root` requires all DAG entry points
          # and exposes chart resources under `out.byKind`. When a workload root
          # is selected by a single Service, promote that Service's outputs onto
          # `root.out`.
          mkParts =
            {
              root,
              extraParts ? { },
              extraRequires ? [ ],
              out ? { },
            }:
            let
              # Non-root resources that no other chart resource depends on.
              dagRootRequires = builtins.filter (
                r: r.outPath != root.outPath && !(builtins.elem "${r.kind}/${r.name}" effectiveDepTargetIds)
              ) effectiveResources;

              allRequires = dagRootRequires ++ extraRequires;

              byKindLookup = builtins.foldl' (
                acc: r:
                acc
                // {
                  ${r.kind} = (acc.${r.kind} or { }) // {
                    ${r.name} = r;
                  };
                }
              ) { } effectiveResources;

              matchingServices =
                if helmDag.isWorkloadKind root.kind then
                  map (e: e.from) (
                    builtins.filter (
                      e: e.type == "selects" && e.from.kind == "Service" && e.to.outPath == root.outPath
                    ) effectiveEdges
                  )
                else
                  [ ];

              promotedServiceOut =
                if root.kind == "Service" then
                  { }
                else if builtins.length matchingServices == 1 then
                  builtins.intersectAttrs {
                    name = null;
                    fqdn = null;
                    selector = null;
                    ports = null;
                    url = null;
                  } (builtins.head matchingServices).out
                else
                  { };

              autoOut =
                promotedServiceOut
                // {
                  byKind = byKindLookup;
                }
                // lib.optionalAttrs (crdBuilders != { }) {
                  crds = crdBuilders;
                };

              effectiveOut = autoOut // out;
              collision = helpers.mergeCollide {
                inherit (scope) fail;
                error = names: {
                  message =
                    if names == "root" then
                      "importChart (${releaseName}): `extraParts` cannot define `root`, because `mkParts` builds `root` itself."
                    else
                      "importChart (${releaseName}): `extraParts` defines ${names}, which collides with a resource part rendered by the chart.";
                  fix =
                    if names == "root" then
                      "Remove `root` from `extraParts`, and pass `root`, `extraRequires`, or `out` directly to `mkParts`."
                    else
                      "Rename ${names} in `extraParts`.";
                };
              };
            in
            collision (collision attrs extraParts) {
              root = {
                resource = root;
                requires = allRequires;
                out = effectiveOut;
              };
            };
        };
    in
    collectionWith { };
}
