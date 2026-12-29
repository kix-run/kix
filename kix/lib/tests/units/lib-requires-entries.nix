# Tests for the entries of `requires`, `extraDeps`, `root.requires`, and
# `root.postHooks` (`resourcesIn` in core/resource.nix). An entry is a
# resource, a dependency, or null.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  ...
}:

let
  resource = import ../../core/resource.nix { inherit lib; };

  # Return a cluster whose package puts `entry` in the list `list`.
  clusterWith =
    list: entry:
    mkCluster [
      {
        instances.x.app.package = {
          meta.version = "test";
          build =
            { self, scope, ... }:
            let
              configMap =
                name: extra:
                scope.mkResource (
                  {
                    apiVersion = "v1";
                    kind = "ConfigMap";
                    inherit name;
                  }
                  // extra
                );
            in
            {
              first = configMap "first" { };
              main = configMap "main" {
                requires = [ self.first ] ++ lib.optional (list == "requires") entry;
                extraDeps = lib.optional (list == "extraDeps") entry;
              };
              root = {
                resource = self.main;
                requires = [ self.first ] ++ lib.optional (list == "root.requires") entry;
                postHooks = lib.optional (list == "root.postHooks") entry;
              };
            };
        };
      }
    ];
  lists = [
    "requires"
    "extraDeps"
    "root.requires"
    "root.postHooks"
  ];

  mainOf = cluster: byName "main" (ofKind "ConfigMap" (manifests cluster));
  plain = mainOf (clusterWith "none" null);

in
{
  lib-requires-skips-null =
    lib.all (list: mainOf (clusterWith list null) == plain) lists
    || throw "a null entry in requires, extraDeps, root.requires, or root.postHooks changes the object";

  lib-requires-refuses-other-values =
    let
      accepted = builtins.filter (list: !(evalFails (clusterWith list "first"))) lists;
      fail = e: e;
      refuse =
        entry:
        builtins.head (
          resource.resourcesIn {
            inherit fail;
            list = "`requires` of Job 'x'";
          } [ entry ]
        );
      text = refuse "first";
      set = refuse { a = 1; };
    in
    (
      accepted == [ ]
      && text.id == "K1631"
      &&
        text.message == "`requires` of Job 'x' has an entry that is not a resource: a value of type string."
      && lib.hasInfix "a set with the attributes a." set.message
    )
    || throw "accepted in: ${toString accepted}. Messages: ${
      builtins.toJSON [
        text
        set
      ]
    }";
}
