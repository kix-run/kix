# Tests that a resource in a list, at the top of a package's parts or in a
# folder, is a part like any other: the cluster renders it and checks it.
# Loaded by ../default.nix with the other files in this directory.

{
  mkCluster,
  manifests,
  ofKind,
  evalFails,
  ...
}:

let
  # A package with one ConfigMap, and the parts `more` returns for a function
  # that builds another one.
  clusterWith =
    more:
    mkCluster [
      {
        instances.x.app.package = {
          meta.version = "test";
          build =
            { self, scope, ... }:
            let
              configMap =
                name: data:
                scope.mkResource {
                  apiVersion = "v1";
                  kind = "ConfigMap";
                  inherit name data;
                };
            in
            {
              main = configMap "main" { from = "main"; };
              root = self.main;
            }
            // more configMap;
        };
      }
    ];
  namesIn = cluster: map (m: m.metadata.name) (ofKind "ConfigMap" (manifests cluster));
in
{
  # Nothing references these objects, so only the list holds them.
  parts-in-lists-are-rendered =
    let
      names = namesIn (
        clusterWith (configMap: {
          listed = [
            (configMap "first" { })
            null
            [ (configMap "nested" { }) ]
            { inner = configMap "in-a-set" { }; }
          ];
          folder.listed = [ (configMap "in-a-folder" { }) ];
          plain = [
            "text"
            1
          ];
        })
      );
      expected = [
        "first"
        "in-a-folder"
        "in-a-set"
        "main"
        "nested"
      ];
    in
    builtins.sort builtins.lessThan names == expected
    || throw "ConfigMaps rendered: ${builtins.toJSON names}";

  # Two objects of one kind and name are refused, also when a list holds one
  # of them.
  parts-in-lists-are-checked = evalFails (
    clusterWith (configMap: {
      listed = [ (configMap "main" { from = "list"; }) ];
    })
  );
}
