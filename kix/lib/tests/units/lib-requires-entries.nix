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

  # Return the lines of `text` without comments, joined.
  codeOf = text: lib.concatMapStringsSep " " code (lib.splitString "\n" text);
  groupsOf = regex: text: builtins.filter builtins.isList (builtins.split regex text);
  # Return the names of the lists in `text` that leave out null by hand, with
  # a filter or with `lib.optional (x != null) x`.
  byHand =
    text:
    lib.concatMap (
      list:
      let
        entries = builtins.elemAt list 1;
        optional = groupsOf "lib\\.optional \\(([A-Za-z.]+) != null\\) ([A-Za-z.]+)" entries;
      in
      lib.optional (
        groupsOf "filter \\([a-z]+: [a-z]+ != null\\)" entries != [ ]
        || lib.any (names: builtins.elemAt names 0 == builtins.elemAt names 1) optional
      ) (builtins.head list)
    ) (groupsOf "(requires|extraDeps|postHooks|crRequires) =([^;]*);" (codeOf text));
  filters = lib.concatMap (
    file: map (list: "${list} in ${toString file}") (byHand (builtins.readFile file))
  ) (nixFiles ../../../packages);
  sample = ''
    requires =
      # A comment; with a semicolon.
      builtins.filter (r: r != null) [ self.a ];
    postHooks = [ self.b ] ++ lib.optional (self.c != null) self.c;
    crRequires = lib.optional (config.d != null) self.d;
    containers = builtins.filter (c: c != null) [ e ];
  '';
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

  lib-requires-no-null-filter =
    filters == [ ]
    || throw "list the part itself, because these lists skip null: ${builtins.concatStringsSep ", " filters}";

  lib-requires-no-null-filter-sample =
    byHand sample == [
      "requires"
      "postHooks"
    ]
    || throw "found ${builtins.toJSON (byHand sample)}";
}
