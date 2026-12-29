# Tests for the entries of `requires`, `extraDeps`, `root.requires`, and
# `root.postHooks` (`resourcesIn` in core/resource.nix). An entry is a
# resource, a dependency, or null. A source test refuses a filter for null.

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
  inherit (import ../source-lines.nix { inherit lib; }) nixFiles code;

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

  # The list of the filter starts on the next line or names a part, so a
  # filter over other values passes.
  filterForNull = ".*(requires =|\\+\\+) *(builtins|lib)\\.filter \\(([a-z]+): [a-z]+ != null\\) ([[(]|.*self\\..*)";
  filters = lib.concatMap (
    file:
    lib.concatLists (
      lib.imap1 (
        n: line:
        lib.optional (builtins.match filterForNull (code line) != null) "${toString file}:${toString n}"
      ) (lib.splitString "\n" (builtins.readFile file))
    )
  ) (nixFiles ../../../packages);
in
{
  lib-requires-skips-null =
    lib.all (list: mainOf (clusterWith list null) == plain) lists
    || throw "a null entry in requires, extraDeps, root.requires, or root.postHooks changes the object";

  lib-requires-refuses-other-values =
    let
      accepted = builtins.filter (list: !(evalFails (clusterWith list "first"))) lists;
    in
    accepted == [ ] || throw "a string is accepted in: ${builtins.concatStringsSep ", " accepted}";

  lib-requires-no-null-filter =
    filters == [ ]
    || throw "remove the filter, because requires and postHooks skip null, at: ${builtins.concatStringsSep ", " filters}";
}
