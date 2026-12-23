# Tests for a dependency's view in `requires` and `extraDeps`: the resource
# depends on the main resource of the instance the view stands for.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  kixKeys,
  mkCluster,
  manifests,
  byName,
  ...
}:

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
    (
      { ref, ... }:
      {
        namespaces.x = { };
        namespaces.y = { };
        instances.x.server.package = {
          meta.version = "test";
          build =
            { self, scope, ... }:
            {
              main = configMap scope "server" { };
              root = self.main;
            };
        };
        instances.y.client = {
          deps.server = ref.x.server;
          package = {
            meta.version = "test";
            build =
              {
                self,
                scope,
                server,
                ...
              }:
              {
                first = configMap scope "first" { requires = [ server ]; };
                second = configMap scope "second" { extraDeps = [ server ]; };
                root = {
                  resource = self.first;
                  requires = [ self.second ];
                };
              };
          };
        };
      }
    )
  ];

  dependsOn =
    name:
    lib.splitString "," (
      (byName name (manifests cluster)).metadata.annotations.${kixKeys.dependsOn} or ""
    );
  server = builtins.unsafeDiscardStringContext cluster.instances.x.server.raw.main.out.identityHash;
in
{
  lib-requires-dependency =
    (
      builtins.elem "requires:${server}" (dependsOn "first")
      && builtins.elem "extra:${server}" (dependsOn "second")
    )
    || throw "dependencies: ${
      builtins.toJSON {
        inherit server;
        first = dependsOn "first";
        second = dependsOn "second";
      }
    }";
}
