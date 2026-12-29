# clusters/test-helm.nix: Tests the Helm bridge with a local test chart.
#
# Verifies that importChart produces valid resources that pass
# through buildCluster, dependency tracking, and validation.

{ kix }:

let
  # Local test chart (no network fetch needed).
  testChartPath = ./test-helm/helm-test-chart;

  # Inline package using importChart with a local chart path.
  testChartPackage =
    { scope, lib }:
    {
      meta = {
        version = "0.1.0";
      };

      options.values = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
      };
      options.helmVersion = lib.mkOption { type = lib.types.str; };

      build =
        { config, scope, ... }:
        let
          resources = scope.helm.importChart {
            chart = testChartPath;
            inherit scope;
            inherit (config) helmVersion;
            values = {
              replicaCount = 2;
              image.tag = "1.27-alpine";
            }
            // (config.values or { });
            releaseName = scope.instanceName;
          };
        in
        resources.mkParts {
          root = resources.autoRoot;
        };
    };
in

kix.buildCluster {
  name = "test-helm";
  modules = [
    {
      namespaces.test-helm = { };

      instances.test-helm = {
        test-app = {
          package = testChartPackage;
          aliases = [ "test-chart" ];
          config = {
            helmVersion = "4";
            values = {
              service.port = 8080;
            };
          };
        };
        # The same chart, so that a new Helm 3 or a new default of it shows up
        # in this cluster's manifests.
        test-app-helm-3 = {
          package = testChartPackage;
          config = {
            helmVersion = "3";
            values = {
              service.port = 8080;
            };
          };
        };
      };
    }
  ];
}
