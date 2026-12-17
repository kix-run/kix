# Import Helm charts as Kix resources.
#
# Inline use:
#     package = kix.helmChart { repo = "..."; name = "loki"; version = "..."; hash = "..."; };
#   The root is the chart's only Service, else its only workload. For a
#   chart with several, name it: `root = { kind = "Service"; name = "loki"; };`.
#
# Package use:
#     build = { scope, ... }:
#       let resources = scope.helm.importChart { chart = ...; scope = ...; };
#       in resources.mkParts { root = resources.get "Deployment" "foo"; };
#
# `mkParts` exposes every resource through `out.byKind`. For a workload root
# selected by exactly one Service, it also promotes that Service's outputs.
#
# A chart fetch and a chart render take one of two routes, chosen by
# `helmRoute`:
#
# - "placeholder" (the `kix` builder): Nix does not run Helm. A fetch and a
#   render are placeholder derivations of system `kix-helm`, which no Nix
#   machine can build. The `kix` command reads each one whose output
#   evaluation needs, runs the Helm release its spec names, writes the output
#   into Kix's own store, and evaluates again.
# - "nix" (the `nix` builder): a fetch and a render are ordinary derivations
#   that run the same Helm release, and evaluation reads their output through
#   import from derivation.
#
# Both routes build the Helm command line from the same spec, and a chart
# fetch has the same store path under both.

{
  lib,
  # The nixpkgs package set. Only the "nix" route uses it.
  pkgs ? null,
  # "placeholder" or "nix", as described above.
  helmRoute ? "placeholder",
  # Return the resource list a render derivation's output holds. Tests
  # replace it to evaluate a chart import without running Helm.
  readRender ? drv: builtins.fromJSON (builtins.readFile drv),
}:

assert lib.assertOneOf "helmRoute" helmRoute [
  "placeholder"
  "nix"
];

let
  inherit (import ./core/error.nix { inherit lib; }) fail;

  render = import ./helm/render.nix { inherit lib pkgs helmRoute; };
  wrap = import ./helm/wrap.nix { inherit lib; };
  chartImport = import ./helm/import-chart.nix { inherit lib render readRender; };
  inherit (chartImport) importChart;
in

{
  inherit (render)
    fetchHelmChart
    fetchSpec
    helmPullArgs
    helmTemplateDerivation
    kixOwnedHelmFlags
    checkExtraFlags
    renderSpec
    helmTemplateArgs
    ;

  inherit (wrap) isClusterScopedKind;

  inherit (chartImport) importChart importChartCrds;

  wrapHelmResource = fail {
    id = "K5369";
    message = "`wrapHelmResource` was removed, so Kix stopped evaluation. Wrapping a single chart object bypassed the chart-wide settings and resource wiring that `importChart` applies.";
    fix = "Render the chart with `scope.helm.importChart` (or `scope.helm.importChartCrds` for CustomResourceDefinitions only) and select the resource from the returned collection.";
  };

  # Build an inline chart package with a `values` option. Uses `root = { kind; name; }`
  # when provided, or `autoRoot` otherwise.
  helmChart =
    {
      repo,
      name,
      version,
      hash,
      releaseName ? name,
      root ? null,
      includeCrds ? true,
      includeHooks ? true,
      kubeVersion ? null,
      extraFlags ? [ ],
      strip ? { },
      preserveAnnotationPrefixes ? [ ],
      patchResources ? lib.id,
      extraEdges ? [ ],
      # Scorecard findings accepted on the chart's objects, as `importChart`
      # takes them.
      accept ? { },
      # Why the chart's workloads use the controls Kix reads from their pods,
      # as `importChart` takes it.
      needs ? { },
      # What the package says about each custom kind of the chart, as
      # `importChart` takes it.
      kinds ? { },
      # The Helm major version to render with, as a string such as "3".
      helmVersion ? render.newestHelmMajor,
      # Extra meta merged over the defaults, such as `metaExtra.owner`.
      metaExtra ? { },
    }:
    {
      scope,
      lib,
      ...
    }:
    {
      meta = {
        inherit version;
      }
      // metaExtra;

      options.values = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        description = "Helm values for the chart.";
      };

      build =
        { config, scope, ... }:
        let
          chart = render.fetchHelmChart {
            inherit
              repo
              name
              version
              hash
              ;
          };
          resources = importChart {
            inherit
              chart
              scope
              releaseName
              includeCrds
              includeHooks
              kubeVersion
              extraFlags
              strip
              preserveAnnotationPrefixes
              patchResources
              extraEdges
              accept
              needs
              kinds
              helmVersion
              ;
            values = config.values or { };
          };
        in
        resources.mkParts {
          root = if root == null then resources.autoRoot else resources.get root.kind root.name;
        };
    };
}
