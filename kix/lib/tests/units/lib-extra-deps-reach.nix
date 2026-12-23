# Tests that a resource which names root, or a resource root reaches, in
# `requires` or `extraDeps` belongs to the instance: its PackageInstance waits
# for the resource, and no warning calls it unreferenced.
# Loaded by ../default.nix with the other files in this directory.

{ mkCluster, ... }:

let
  configMap =
    scope: name: args:
    scope.mkResource (
      {
        apiVersion = "v1";
        kind = "ConfigMap";
        inherit name;
        data.key = name;
      }
      // args
    );

  cluster = mkCluster [
    {
      namespaces.x = { };
      instances.x.app.package = {
        meta.version = "test";
        build =
          { self, scope, ... }:
          {
            main = configMap scope "main" { };
            byRequires = configMap scope "by-requires" { requires = [ self.main ]; };
            byExtraDeps = configMap scope "by-extra-deps" { extraDeps = [ self.main ]; };
            alone = configMap scope "alone" { };
            root = self.main;
          };
      };
    }
  ];

  unreferenced = map (w: w.object.name) (
    builtins.filter (
      w: w.rule == "library.unreferencedResource"
    ) cluster.instances.x.app._diagnostics.warnings
  );
in
{
  lib-extra-deps-reach =
    unreferenced == [ "alone" ] || throw "unreferenced resources: ${builtins.toJSON unreferenced}";
}
