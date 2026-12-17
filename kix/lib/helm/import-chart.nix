# Render a chart and turn its objects into Kix resources: `importChart` for
# a whole chart, `importChartCrds` for its CustomResourceDefinitions only.

{
  lib,
  # `./render.nix`, applied to the route.
  render,
  # Return the resource list a render derivation's output holds.
  readRender,
}:

let
  inherit (import ../core/error.nix { inherit lib; }) fail;
  helmDag = import ../helm-dag.nix { inherit lib; };
  inherit (import ./wrap.nix { inherit lib; }) wrapChartObject;
  inherit (import ./kinds.nix { inherit lib; }) chartKinds;
  inherit (import ./checks.nix { inherit lib; }) chartObjectArgs;
  inherit (import ./collection.nix { inherit lib; }) mkResourceCollection;
  inherit (render) helmTemplateDerivation newestHelmMajor;
in

{
  # Render a chart's CRDs and wrap them as cluster-scoped resources.
  importChartCrds =
    {
      chart,
      scope,
      releaseName ? "release",
      values ? { },
      helmVersion ? newestHelmMajor,
    }:
    let
      raw = readRender (helmTemplateDerivation {
        inherit
          chart
          releaseName
          values
          helmVersion
          ;
        includeHooks = false;
        kubeVersion = "1.32.0";
      });
      crds = builtins.filter (
        r: r != null && builtins.isAttrs r && (r.kind or "") == "CustomResourceDefinition"
      ) raw;
    in
    map (r: wrapChartObject { inherit scope; } { resource = r; }) crds;

  # Render a chart with `helm template` and return a resource collection for use
  # inside a package's `build` function.
  importChart =
    {
      chart,
      scope,
      values ? { },
      releaseName ? "release",
      namespace ? scope.namespaceName,
      includeCrds ? true,
      includeHooks ? true,
      extraFlags ? [ ],
      kubeVersion ? null,
      # The Helm major version to render with, as a string such as "3".
      helmVersion ? newestHelmMajor,

      strip ? { },
      preserveAnnotationPrefixes ? [ ],

      patchResources ? lib.id,

      # Extra intra-chart dependency edges `{ from = { kind; name; }; to = { kind; name; }; }`
      # injected before wrapping when DAG reconstruction cannot infer them from
      # manifest references. `from` depends on `to`.
      extraEdges ? [ ],

      # Context-carrying values (such as `loki.out.fqdn`) passed to each chart
      # workload's `scope.mkHelmWorkload`, so edge analysis discovers their
      # egress dependencies. The dependency must also be declared in the
      # `build` function arguments so its Services appear in `serviceRegistry`.
      # Use this for values that `deps` does not collect automatically, such as
      # nested `dep.out.byKind` outputs.
      networkDeps ? [ ],

      # Cross-package DI dependencies referenced by the chart's manifests.
      # Context-carrying strings at `dep.out.*` are merged into `networkDeps`.
      deps ? [ ],

      # Scorecard findings the package accepts on the chart's objects:
      # `accept."<Kind>/<name>" = [ { rule; container; reason; } ]`. Each
      # list is the `accept` argument of the builder that wraps the object.
      accept ? { },

      # Why the chart's workloads use the controls Kix reads from their
      # pods: `needs."<Kind>/<name>" = { hostPath = "<reason>"; }`. Each
      # entry is the `needs` argument of the builder that wraps the object.
      needs ? { },

      # What the package says about each custom kind the chart ships or
      # renders, as `scope.mkCRD` says it: `kinds.<Kind> = { holdsData;
      # replaceOnChange; }`. Each answer applies to the handle
      # `crds.<Kind>` builds custom resources with and to the chart's own
      # objects of that kind. A key `"<group>/<Kind>"` names a kind that
      # the chart has in more than one group.
      kinds ? { },
    }:
    let
      failChart = scope.fail or fail;
      chartLabel = "scope.helm.importChart (${releaseName}) in ${namespace}/${
        scope.instanceName or releaseName
      }";

      # Collect context-carrying strings from each dependency's top-level `out`
      # attributes so the network policy generator discovers cross-package
      # egress when a chart interpolates them. Nested values such as
      # `dep.out.byKind` must be passed through `networkDeps`.
      depContextValues = builtins.concatMap (
        dep:
        let
          outAttrs = dep.out or { };
        in
        builtins.filter (v: builtins.isString v && builtins.getContext v != { }) (
          builtins.attrValues outAttrs
        )
      ) deps;

      templateDrv = helmTemplateDerivation {
        failWith = failChart;
        inherit
          chart
          releaseName
          namespace
          values
          includeCrds
          includeHooks
          extraFlags
          kubeVersion
          helmVersion
          ;
      };

      isTestHook =
        r:
        let
          annotations = r.metadata.annotations or { };
          hookVal = annotations."helm.sh/hook" or "";
        in
        lib.hasInfix "test" hookVal;

      expandedResources = builtins.concatMap (
        r:
        if
          r != null && builtins.isAttrs r && (r.kind or "") == "List" && builtins.isList (r.items or null)
        then
          r.items
        else
          [ r ]
      ) (readRender templateDrv);

      filteredResources = builtins.filter (
        r:
        r != null
        && builtins.isAttrs r
        && r != { }
        && r ? kind
        && r ? metadata
        && builtins.isAttrs r.metadata
        && r.metadata ? name
        && !(isTestHook r)
      ) expandedResources;

      patchedResources = patchResources filteredResources;

      rawByKindName = builtins.listToAttrs (
        map (r: {
          name = helmDag.resourceId r;
          value = r;
        }) patchedResources
      );
      resolvedExtraEdges = map (
        e:
        let
          fromId = "${e.from.kind}/${e.from.name}";
          toId = "${e.to.kind}/${e.to.name}";
        in
        assert
          rawByKindName ? ${fromId}
          || failChart {
            message = "importChart (${releaseName}): `extraEdges` entry `from` names `${fromId}`, which does not match any resource rendered by the chart. Kix stopped the build.";
            fix = "Update `from` to the `{ kind; name; }` of a resource the chart renders, or remove this `extraEdges` entry.";
          };
        assert
          rawByKindName ? ${toId}
          || failChart {
            message = "importChart (${releaseName}): `extraEdges` entry `to` names `${toId}`, which does not match any resource rendered by the chart. Kix stopped the build.";
            fix = "Update `to` to the `{ kind; name; }` of a resource the chart renders, or remove this `extraEdges` entry.";
          };
        {
          from = rawByKindName.${fromId};
          to = rawByKindName.${toId};
          type = "extra";
        }
      ) extraEdges;

      rawEdges = helmDag.inferEdges patchedResources ++ resolvedExtraEdges;
      rawDepsMap = helmDag.buildDepsMap rawEdges;

      chartKindsOf = chartKinds {
        inherit kinds failChart chartLabel;
        rawResources = patchedResources;
        instanceLabel = "${namespace}/${scope.instanceName or releaseName}";
      };

      objectArgs = chartObjectArgs {
        inherit
          accept
          needs
          failChart
          releaseName
          ;
        renderedIds = rawByKindName;
        checkAccept = scope._checkAccept;
      };
      inherit (objectArgs) absentAccept;

      wrapObject = wrapChartObject {
        inherit scope strip preserveAnnotationPrefixes;
        networkDeps = networkDeps ++ depContextValues;
        argsOf =
          raw:
          let
            declaration = chartKindsOf.declarationOf raw;
          in
          objectArgs.argsOf raw // lib.optionalAttrs (declaration != null) { _crd = declaration; };
      };

      indexByRawId = builtins.listToAttrs (
        lib.imap0 (i: raw: {
          name = helmDag.resourceId raw;
          value = i;
        }) patchedResources
      );

      # Wrap each resource with its DAG-inferred requires. Looking up
      # dependencies in `wrappedResources` by index is safe because Kubernetes
      # resource dependencies are acyclic.
      wrappedResources =
        assert chartKindsOf.checked;
        assert objectArgs.checked;
        map (
          raw:
          let
            requires = builtins.concatMap (
              depId:
              lib.optional (indexByRawId ? ${depId}) (builtins.elemAt wrappedResources indexByRawId.${depId})
            ) (rawDepsMap.${helmDag.resourceId raw} or [ ]);
          in
          builtins.deepSeq absentAccept (
            (
              let
                wrapped = wrapObject {
                  resource = raw;
                  inherit requires;
                };
              in
              # Every object carries the entries for objects the chart did
              # not render, so the instance sees them whichever objects it
              # ships.
              wrapped
              // lib.optionalAttrs (absentAccept != [ ]) {
                _build = wrapped._build // {
                  acceptAbsent = absentAccept;
                };
              }
            )
          )
        ) patchedResources;

      wrappedEdges = builtins.concatMap (
        e:
        let
          fromId = helmDag.resourceId e.from;
          toId = helmDag.resourceId e.to;
        in
        lib.optional (indexByRawId ? ${fromId} && indexByRawId ? ${toId}) {
          from = builtins.elemAt wrappedResources indexByRawId.${fromId};
          to = builtins.elemAt wrappedResources indexByRawId.${toId};
          inherit (e) type;
        }
      ) rawEdges;
    in
    mkResourceCollection {
      inherit
        scope
        releaseName
        wrappedResources
        wrappedEdges
        needs
        failChart
        ;
      inherit (chartKindsOf) crdsOf;
    };
}
