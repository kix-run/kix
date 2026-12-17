# Small value helpers shared across the library.
{ lib }:

rec {
  # Return `value` with the string context of every string in it dropped.
  discardContextDeep =
    value:
    if builtins.isString value then
      builtins.unsafeDiscardStringContext value
    else if builtins.isAttrs value then
      lib.mapAttrs (_: discardContextDeep) value
    else if builtins.isList value then
      map discardContextDeep value
    else
      value;

  # Split `s` at each comma outside brackets and double quotes, as the CLI
  # splits `kix.run/cede-fields` (`split_outside` in
  # cli/kix/src/cluster/apply/ssa.rs). A list selector such as
  # `[port=53,protocol="UDP"]` stays in one piece.
  splitOutsideBrackets =
    s:
    let
      step =
        acc: c:
        if acc.quoted then
          acc
          // {
            current = acc.current + c;
            escaped = !acc.escaped && c == "\\";
            quoted = acc.escaped || c != "\"";
          }
        else if c == "," && acc.depth == 0 then
          acc
          // {
            pieces = acc.pieces ++ [ acc.current ];
            current = "";
          }
        else
          acc
          // {
            current = acc.current + c;
            quoted = c == "\"";
            depth =
              if c == "[" then
                acc.depth + 1
              else if c == "]" && acc.depth > 0 then
                acc.depth - 1
              else
                acc.depth;
          };
      end = builtins.foldl' step {
        pieces = [ ];
        current = "";
        depth = 0;
        quoted = false;
        escaped = false;
      } (lib.stringToCharacters s);
    in
    end.pieces ++ [ end.current ];

  # Return `v` as a string without its string context, for use in attribute
  # names, messages, and comparisons.
  plain = v: builtins.unsafeDiscardStringContext (toString v);

  # Return `v` when it is a list, and `[ ]` otherwise. Helm charts can render
  # an explicit null, which `or` does not replace.
  listOr = v: if builtins.isList v then v else [ ];

  # Return `v` when it is an attribute set, and `{ }` otherwise, for the same
  # reason as `listOr`.
  attrsOr = v: if builtins.isAttrs v then v else { };

  # Return the API group of an `apiVersion`, or "" for the core group (`v1`).
  groupOf =
    apiVersion:
    let
      parts = lib.splitString "/" apiVersion;
    in
    if builtins.length parts > 1 then builtins.head parts else "";

  # Return the entries of a comma-separated annotation value, trimmed, without
  # empty entries.
  splitList = s: builtins.filter (x: x != "") (map lib.trim (lib.splitString "," (toString s)));

  # Return the namespace of a rendered manifest, or "cluster-scoped" for a
  # manifest without one.
  namespaceOf = m: m.metadata.namespace or "cluster-scoped";

  # Return a package's `reason` for a limit as the sentence messages add,
  # "Reason: <reason>.", or "" when `reason` is null. The full stop is added
  # when the reason has none.
  reasonSentence =
    reason:
    lib.optionalString (reason != null)
      "Reason: ${reason}${lib.optionalString (!(lib.hasSuffix "." (lib.trim reason))) "."}";

  # Return `instance` (`<namespace>/<name>`) as messages show it. `addedFor`
  # is null or the `_autoInstantiatedFor` list of an instance that
  # auto-instantiation added, and the label then names those instances.
  instanceLabel =
    instance: addedFor:
    if addedFor == null || addedFor == [ ] then
      instance
    else
      "${instance} (auto-instantiated for ${builtins.concatStringsSep ", " addedFor})";

  # Return the name in `known` closest to `name`, or null when none is close
  # enough to be the same name misspelt.
  nearest =
    known: name:
    let
      scored = map (k: {
        name = k;
        distance = lib.strings.levenshtein name k;
      }) known;
      best = builtins.foldl' (a: b: if a == null || b.distance < a.distance then b else a) null scored;
    in
    if best != null && best.distance <= lib.max 2 (builtins.stringLength name / 3) then
      best.name
    else
      null;
}
