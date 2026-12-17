# Build Roles and ClusterRoles with their bindings from intents (`watch`,
# `reconcile`, `own`, and the rest), and read the roles a package vendors
# from upstream, as `scope.rbac.*` exposes them. The cluster check in
# `eval/validate-rbac.nix` checks the resource names of every role.

{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail;
  markers = import ../core/markers.nix { inherit lib; };

  mkRef = apiGroup: resource: {
    inherit apiGroup resource;
    resourceNames = null;
  };

  # Return the file names `scripts/vendor-crds.py` writes for the roles a
  # `sources.txt` names as `Kind/name`: `<kind>-<name>.json`, lowercase
  # kind, with `:` written as `_`.
  vendoredFileNames =
    sourcesText:
    lib.concatMap (
      line:
      let
        words = builtins.filter (w: builtins.isString w && w != "") (builtins.split "[ \t]+" line);
      in
      if words == [ ] || lib.hasPrefix "#" (builtins.head words) then
        [ ]
      else
        map (
          selector:
          let
            parts = lib.splitString "/" selector;
          in
          "${lib.toLower (builtins.head parts)}-${
            builtins.replaceStrings [ ":" ] [ "_" ] (lib.concatStringsSep "/" (builtins.tail parts))
          }.json"
        ) (builtins.tail words)
    ) (lib.splitString "\n" sourcesText);

  rule =
    ref: verbs:
    {
      apiGroups = [ ref.apiGroup ];
      resources = [ ref.resource ];
      inherit verbs;
    }
    // lib.optionalAttrs (ref.resourceNames != null) { inherit (ref) resourceNames; };

  mkIntent =
    f: refOrRefs: if builtins.isList refOrRefs then builtins.concatMap f refOrRefs else f refOrRefs;

  buildRoleSet =
    roleKind: bindingKind: mkRes:
    {
      subjects,
      labels ? { },
      roles,
    }:
    builtins.listToAttrs (
      lib.concatMap (
        roleName:
        let
          entry = roles.${roleName};
          rules = if builtins.isList entry then entry else entry.rules;
          bindingName = if builtins.isList entry then roleName else entry.bindingName or roleName;
          role = mkRes {
            apiVersion = "rbac.authorization.k8s.io/v1";
            kind = roleKind;
            name = roleName;
            inherit labels;
            extra.rules = rules;
          };
          binding = mkRes {
            apiVersion = "rbac.authorization.k8s.io/v1";
            kind = bindingKind;
            name = bindingName;
            inherit labels;
            extra = {
              roleRef = {
                apiGroup = "rbac.authorization.k8s.io";
                kind = roleKind;
                name = role.out.name;
              };
              inherit subjects;
            };
          };
        in
        [
          {
            name = roleName;
            value = role;
          }
          {
            name = "${roleName}-binding";
            value = binding;
          }
        ]
      ) (builtins.attrNames roles)
    );

in
rec {

  # Return the Role or ClusterRole that `file` holds, with every resource
  # name in its rules marked as upstream's. `file` must be a role that
  # `scripts/vendor-crds.py` wrote: a JSON file in a directory named
  # `rbac`, which the `sources.txt` beside it names. The cluster check
  # warns about an unknown resource name in these rules and leaves the rules
  # unchanged, because the package cannot correct upstream's file.
  vendored =
    file:
    let
      dir = dirOf file;
      fileName = baseNameOf (toString file);
      sources = dir + "/sources.txt";
      shown = "${baseNameOf (toString (dirOf dir))}/${baseNameOf (toString dir)}/${fileName}";
      fix = "Pass a role file that scripts/vendor-crds.py writes, such as ./rbac/clusterrole-manager-role.json. To vendor another role, add it to rbac/sources.txt as Kind/name and run uv run scripts/vendor-crds.py <package>. Write rules of your own with scope.rbac.group and the intents.";
      role = builtins.fromJSON (builtins.readFile file);
    in
    if !(builtins.isPath file) then
      fail {
        message = "scope.rbac.vendored takes a path to a role file, such as ./rbac/clusterrole-manager-role.json, and got ${builtins.typeOf file}.";
        inherit fix;
      }
    else if baseNameOf (toString dir) != "rbac" || !(builtins.pathExists sources) then
      fail {
        message = "scope.rbac.vendored: ${shown} is not in an rbac/ directory with a sources.txt. Kix accepts only roles vendored from upstream there, because it warns instead of stopping the build when their rules name a resource that does not exist.";
        inherit fix;
      }
    else if !(builtins.elem fileName (vendoredFileNames (builtins.readFile sources))) then
      fail {
        message = "scope.rbac.vendored: rbac/sources.txt does not name the role in ${shown}, so it is not a role vendored from upstream.";
        inherit fix;
      }
    else
      role
      // lib.optionalAttrs (role ? rules) {
        rules = markers.markRbacSource { file = shown; } role.rules;
      };

  group =
    apiGroup: resources:
    lib.genAttrs resources (r: mkRef apiGroup r) // { __functor = _: r: mkRef apiGroup r; };

  core = group "" [
    "configmaps"
    "endpoints"
    "events"
    "namespaces"
    "nodes"
    "persistentvolumeclaims"
    "persistentvolumes"
    "pods"
    "secrets"
    "serviceaccounts"
    "services"
  ];

  restrictTo = names: ref: ref // { resourceNames = names; };

  sub = suffix: ref: mkRef ref.apiGroup "${ref.resource}/${suffix}";

  watch = mkIntent (ref: [
    (rule ref [
      "get"
      "list"
      "watch"
    ])
  ]);

  reconcile = mkIntent (ref: [
    (rule ref [
      "get"
      "list"
      "watch"
    ])
    (rule ref [
      "patch"
      "update"
    ])
    (rule (sub "status" ref) [
      "patch"
      "update"
    ])
  ]);

  finalize = mkIntent (ref: [ (rule (sub "finalizers" ref) [ "update" ]) ]);

  own = mkIntent (ref: [
    (rule ref [
      "get"
      "list"
      "watch"
      "create"
      "delete"
    ])
  ]);

  readWrite = mkIntent (ref: [
    (rule ref [
      "get"
      "list"
      "watch"
      "create"
      "update"
      "delete"
    ])
  ]);

  full = mkIntent (ref: [
    (rule ref [
      "get"
      "list"
      "watch"
      "create"
      "update"
      "delete"
      "patch"
    ])
  ]);

  emit = mkIntent (ref: [
    (rule ref [
      "create"
      "patch"
    ])
  ]);

  watchAndFinalize = mkIntent (ref: [
    (rule ref [
      "get"
      "list"
      "watch"
    ])
    (rule (sub "finalizers" ref) [ "update" ])
  ]);

  allow = verbs: mkIntent (ref: [ (rule ref verbs) ]);

  grant =
    intents:
    let
      flat = lib.concatLists intents;
      ruleKey =
        r:
        builtins.unsafeDiscardStringContext (
          builtins.toJSON {
            inherit (r) apiGroups verbs;
            resourceNames = r.resourceNames or null;
          }
        );
      grouped = builtins.foldl' (
        acc: r:
        let
          key = ruleKey r;
        in
        acc
        // {
          ${key} =
            if acc ? ${key} then
              acc.${key}
              // {
                resources = acc.${key}.resources ++ r.resources;
              }
            else
              r;
        }
      ) { } flat;
    in
    builtins.attrValues grouped;

  mkClusterRoleSet = scope: buildRoleSet "ClusterRole" "ClusterRoleBinding" scope.mkClusterResource;

  mkRoleSet = scope: buildRoleSet "Role" "RoleBinding" scope.mkResource;
}
