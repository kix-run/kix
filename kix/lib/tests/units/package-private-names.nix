# Tests that no package under kix/packages names an `_`-prefixed attribute
# of the Kix library other than those packages may use. The library keeps
# its own bookkeeping under such names, such as `_injectedResources` on a
# workload, and a package that sets or reads one goes around the builders.

{ lib, ... }:

let
  # The `_` names a package may use, with why.
  allowed = {
    # Read to tell a resource or an option from other values.
    _type = true;
    # Read for a dependency's namespace and instance name.
    _meta = true;
    # Set on a resource for warnings outside its manifest (package-anatomy).
    _warnings = true;
    # Names the Nix module system uses.
    _module = true;
    _file = true;
    # The key the network policy enforcer interface uses for one intent.
    _single = true;
  };

  nixFiles =
    skip: dir:
    lib.concatLists (
      lib.mapAttrsToList (
        name: type:
        if type == "directory" then
          lib.optionals (!(builtins.elem name skip)) (nixFiles skip (dir + "/${name}"))
        else
          lib.optional (lib.hasSuffix ".nix" name) (dir + "/${name}")
      ) (builtins.readDir dir)
    );

  # Return the `_` names in `file`, each preceded by a character that cannot
  # be part of a longer name.
  namesIn =
    file:
    map (m: builtins.elemAt m 1) (
      builtins.filter builtins.isList (
        builtins.split "(^|[^a-zA-Z0-9_'])(_[a-zA-Z][a-zA-Z0-9]*)" (builtins.readFile file)
      )
    );

  libNames = lib.genAttrs (lib.concatMap namesIn (nixFiles [ "tests" ] ../..)) (_: true);

  # Each package file, by path from kix/packages, to the library names it
  # uses that a package may not.
  offenders = lib.filterAttrs (_: names: names != [ ]) (
    builtins.listToAttrs (
      map (file: {
        name = lib.removePrefix (toString ../../../packages + "/") (toString file);
        value = lib.unique (builtins.filter (n: libNames ? ${n} && !(allowed ? ${n})) (namesIn file));
      }) (nixFiles [ ] ../../../packages)
    )
  );
in
{
  package-private-names-are-not-used =
    offenders == { }
    || throw "packages that name an attribute the Kix library keeps for itself: ${builtins.toJSON offenders}. Build the object with the scope builders instead, or, if packages need the attribute, add it to `allowed` in kix/lib/tests/units/package-private-names.nix and document it.";
}
