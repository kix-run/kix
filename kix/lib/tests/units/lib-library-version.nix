# Tests for `kix.version`, the version of the Kix library. Cluster
# functions, cluster modules, and packages all read it under that name, and
# it equals the workspace version in cli/Cargo.toml, which the Kix program
# reports and compares with the library after evaluation.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  publicKix,
  mkCluster,
  manifests,
  byName,
  ...
}:

let
  cargoVersion =
    (builtins.fromTOML (builtins.readFile ../../../../cli/Cargo.toml)).workspace.package.version;

  # A package that writes the `kix.version` it receives into a ConfigMap,
  # and the version a cluster module saw into another key.
  versionPackage =
    moduleVersion:
    { scope, kix, ... }:
    {
      meta.description = "library version fixture";
      build =
        { self, ... }:
        {
          cm = scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "versions";
            data = {
              package = kix.version;
              module = moduleVersion;
            };
          };
          root = self.cm;
        };
    };

  seen =
    (byName "versions" (
      manifests (mkCluster [
        (
          { kix, ... }:
          {
            namespaces.x = { };
            instances.x.app.package = versionPackage kix.version;
          }
        )
      ])
    )).data;
in
{
  lib-library-version-matches-cargo-toml = publicKix.version == cargoVersion;

  lib-library-version-reaches-packages-and-modules =
    seen == {
      package = cargoVersion;
      module = cargoVersion;
    };

  lib-library-version-comparisons-order-prereleases =
    publicKix.versionAtLeast "0.10.0" "0.10.0-rc.8"
    && !(publicKix.versionAtLeast "0.10.0-rc.8" "0.10.0")
    && publicKix.versionAtLeast "0.10.0-rc.10" "0.10.0-rc.8"
    && publicKix.versionAtMost "0.10.0-rc.8" "0.10.0"
    && publicKix.versionOfTag "v0.10.0-rc.8" == "0.10.0-rc.8"
    # A two-number bound compares only those numbers, as the docs say.
    && publicKix.versionAtLeast "0.11.0-rc.1" "0.11";
}
