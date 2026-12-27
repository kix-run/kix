# Check the custom resources of a build against the OpenAPI schemas of the
# CRDs in the same build, and of the CRDs a reference gives as `definition`
# (check 29). Reports what the API server refuses
# whatever else runs in the cluster: a field the schema does not define, a
# value of the wrong type, and a value outside an `enum`. A missing required
# field is left to the deploy's dry run, because a mutating webhook can fill
# it before the API server looks.
{ lib }:

let
  inherit (import ../core/util.nix { inherit lib; }) listOr nearest;
  normalize = import ../core/normalize.nix { inherit lib; };

  typeText = {
    array = "a list";
    boolean = "a boolean";
    integer = "an integer";
    number = "a number";
    object = "an object";
    string = "a string";
  };
  describeValue =
    v:
    if builtins.isAttrs v then
      "an object"
    else if builtins.isList v then
      "a list"
    else if builtins.isString v then
      "a string"
    else if builtins.isBool v then
      "a boolean"
    else
      "a number";
  hasType =
    type: v:
    {
      array = builtins.isList v;
      boolean = builtins.isBool v;
      integer = builtins.isInt v || (builtins.isFloat v && builtins.floor v == v);
      number = builtins.isInt v || builtins.isFloat v;
      object = builtins.isAttrs v;
      string = builtins.isString v;
    }
    .${type} or true;

  # The fields every object has. The schema of a CRD, or of an object
  # embedded in one, need not list them.
  objectFields = [
    "apiVersion"
    "kind"
    "metadata"
  ];

  # Return `{ message; fix; }` for each problem of `value` at `path`
  # (a list of texts) against the schema node `schema`.
  problemsAt =
    path: schema: value:
    let
      at = lib.concatStrings path;
      intOrString = schema."x-kubernetes-int-or-string" or false;
      type = schema.type or null;
      allowed = schema.enum or null;
      properties = schema.properties or { };
      others = schema.additionalProperties or null;
      isOpen = schema."x-kubernetes-preserve-unknown-fields" or false;
      known =
        properties
        // lib.optionalAttrs (schema."x-kubernetes-embedded-resource" or false) (
          lib.genAttrs objectFields (_: { })
        );
      field = k: path ++ [ (if path == [ ] then k else ".${k}") ];
      unknown = builtins.filter (k: !(known ? ${k})) (builtins.attrNames value);
    in
    if value == null then
      [ ]
    else if intOrString then
      lib.optional (!(builtins.isInt value || builtins.isString value)) {
        message = "${at} is ${describeValue value}, and the CRD takes an integer or a string";
        fix = "Set ${at} to an integer or a string.";
      }
    else if type != null && !(hasType type value) then
      [
        {
          message = "${at} is ${describeValue value}, and the CRD takes ${typeText.${type}}";
          fix = "Set ${at} to ${typeText.${type}}.";
        }
      ]
    else if allowed != null && !(builtins.elem value allowed) then
      [
        {
          message = "${at} is ${builtins.toJSON value}, which the CRD does not allow";
          fix = "Set ${at} to one of: ${lib.concatMapStringsSep ", " builtins.toJSON allowed}.";
        }
      ]
    else if builtins.isList value then
      lib.concatLists (
        lib.imap0 (i: problemsAt (path ++ [ "[${toString i}]" ]) (schema.items or { })) value
      )
    else if !(builtins.isAttrs value) then
      [ ]
    else if schema ? properties then
      lib.concatMap (
        k:
        let
          near = nearest (builtins.attrNames known) k;
          name = lib.concatStrings (field k);
        in
        lib.optional (!isOpen) {
          message = "the CRD has no field ${name}";
          fix =
            if near == null then
              "Remove ${name}, or correct its name."
            else
              "Did you mean ${lib.concatStrings (field near)}? Correct the name, or remove ${name}.";
        }
      ) unknown
      ++ lib.concatMap (k: problemsAt (field k) known.${k} value.${k}) (
        builtins.filter (k: known ? ${k}) (builtins.attrNames value)
      )
    else if builtins.isAttrs others then
      lib.concatMap (k: problemsAt (field k) others value.${k}) (builtins.attrNames value)
    else
      [ ];
in
{
  # Return the failures for `entries`, each `{ r; owner; }`: a manifest and
  # the `<namespace>/<instance>` that owns it, or null. `definitions` are the
  # CRDs that the build only references, as manifests.
  schemaFailures =
    { entries, definitions }:
    let
      # Schema by `<apiVersion>/<Kind>`.
      schemas = builtins.listToAttrs (
        builtins.concatMap (
          crd:
          map (v: {
            name = "${crd.spec.group}/${v.name}/${crd.spec.names.kind}";
            value = {
              crd = crd.metadata.name;
              schema = v.schema.openAPIV3Schema;
            };
          }) (builtins.filter (v: (v.schema or { }) ? openAPIV3Schema) (listOr (crd.spec.versions or [ ])))
        ) (builtins.filter (r: r.kind == "CustomResourceDefinition") (map (e: e.r) entries) ++ definitions)
      );
    in
    builtins.concatMap (
      e:
      let
        r = e.r;
        found = schemas."${r.apiVersion or ""}/${r.kind}" or null;
        ns = r.metadata.namespace or null;
        who =
          "${r.kind} ${lib.optionalString (ns != null) "${ns}/"}${r.metadata.name or "unnamed"}"
          + lib.optionalString (e.owner != null) " (instance ${e.owner})";
        # What Kix sends: nulls and empty wrappers are gone by then.
        body = normalize.normalizeValue (removeAttrs r (objectFields ++ [ "status" ]));
      in
      if found == null then
        [ ]
      else
        map (p: {
          id = "K4947";
          message = "In ${who}, ${p.message} (${found.crd}, version ${lib.last (lib.splitString "/" r.apiVersion)}).";
          inherit (p) fix;
        }) (problemsAt [ ] found.schema body)
    ) entries;
}
