# Refuse a built object whose manifest fields were set with `//`. Kix renders
# an object's `rawManifest`, so such a field never reaches the cluster.
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail;
  inherit (import ../core/workload-kinds.nix { inherit lib; }) builderFor;
  helpers = import ./helpers.nix { inherit lib; };

  # Manifest fields that no builder sets on the object it returns, also when
  # the object's own manifest lacks them.
  manifestFields = [
    "metadata"
    "spec"
    "data"
    "binaryData"
    "stringData"
  ];

  # Return the attributes of the built object `r` that name a manifest field
  # and have no effect.
  unread =
    r:
    let
      m = r.rawManifest;
      added = builtins.filter (f: r ? ${f}) (
        lib.unique (
          manifestFields
          ++ builtins.attrNames (
            removeAttrs m [
              "apiVersion"
              "kind"
            ]
          )
        )
      );
      changed = lib.optional (r.kind != m.kind) "kind" ++ lib.optional (r.name != m.metadata.name) "name";
    in
    added ++ changed;
in
{
  # Return null, or fail when one of the instance's `resources` has a
  # manifest field that was set after the object was built.
  guard =
    {
      namespaceName,
      instanceName,
      resources,
    }:
    let
      problems = builtins.concatMap (
        r:
        let
          fields = unread r;
          inherit (r.rawManifest) kind;
          name = builtins.unsafeDiscardStringContext r.rawManifest.metadata.name;
          builder = builderFor.${kind} or "the builder that made it, such as `scope.mkResource`";
          builderText = if builderFor ? ${kind} then "`${builder}`" else builder;
          list = lib.concatMapStringsSep ", " (f: "`${f}`") fields;
        in
        lib.optional (fields != [ ]) {
          id = "K6061";
          instance = helpers.instKey namespaceName instanceName;
          message = "${list} of ${kind} '${name}' ${
            if builtins.length fields == 1 then "is" else "are"
          } set with `//` on the built object, which does not change its manifest.";
          fix = "Build ${kind} '${name}' again with ${builderText}, and copy the fields to keep from `base.<part>.rawManifest`. If the package has an option for this change, set the option instead.";
        }
      ) resources;
    in
    if problems == [ ] then null else fail problems;
}
