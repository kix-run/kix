# Merge user overrides into a manifest fragment the package builds, and
# refuse overrides of the paths the package sets itself (`kix.mergeGuarded`).
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) failOf;
  reservations = import ./reservations.nix { inherit lib; };

  # Return what is wrong with `entry` of a `locked` list, as a phrase that
  # follows "it", or null.
  lockedProblem =
    entry:
    if builtins.isString entry then
      # A name with a slash, such as a label, has dots too, so the split
      # would lock a path that does not exist.
      if lib.hasInfix "/" entry then "holds a name with a slash" else null
    else if builtins.isList entry then
      null
    else if !(builtins.isAttrs entry) then
      "has type ${builtins.typeOf entry}"
    else if !(entry ? path) then
      "is missing `path`"
    else
      let
        ofFields = reservations.fieldProblem [ "path" "use" ] entry;
      in
      if ofFields != null then ofFields else lockedProblem entry.path;

  # Merge `overrides` into `base` with `lib.recursiveUpdate`, failing if
  # `overrides` touches any attribute path in `locked` or replaces a parent of
  # a locked path with a non-attrset value. `option` is the instance option
  # that holds `overrides`, and the error names it. Set it to null when
  # `overrides` comes from somewhere else, such as an argument of a function
  # the package publishes in `out`. `object` names the Kubernetes object the
  # merge builds, `{ kind; name; namespace ? null; }`, when the instance
  # builds several from one option.
  #
  # A `locked` entry is a path, or an attribute set with `path`. A path is
  # text such as "spec.replicas", or a list when a name in it has a dot. The
  # set may also have:
  #   use              the option that sets this path, which the error names as
  #                    the one to change instead
  #   reason or from   why the package keeps the path, or where its value comes
  #                    from, in place of "which this package sets itself"
  #   fix, id          the fix, and the id of a change record
  # A null parent sets nothing at a path with `reason`, so it is refused only
  # when it removes a value of `base`.
  mergeGuarded =
    {
      scope ? null,
      locked,
      option ? "extraSpec",
      object ? null,
    }:
    base: overrides:
    let
      scopeFail = failOf "mergeGuarded" scope;

      # Return the shortest proper prefix of `path` that `overrides` sets to a
      # non-attrset, or null when none exists.
      replacingAncestor =
        path:
        lib.findFirst (
          prefix:
          lib.hasAttrByPath prefix overrides && !builtins.isAttrs (lib.getAttrFromPath prefix overrides)
        ) null (map (n: lib.take n path) (lib.range 1 (builtins.length path - 1)));

      describe =
        path:
        let
          shown = lib.concatStringsSep "." path;
          ancestor = replacingAncestor path;
          value = lib.getAttrFromPath ancestor overrides;
        in
        if lib.hasAttrByPath path overrides then
          shown
        else if ancestor == null then
          null
        else
          "${shown} (replaced by `${lib.concatStringsSep "." ancestor} = ${
            if value == null then "null" else "<${builtins.typeOf value}>"
          }`)";

      invalid = builtins.concatMap (
        entry:
        let
          problem = lockedProblem entry;
        in
        lib.optional (problem != null) (
          reservations.invalidEntry {
            helper = "mergeGuarded";
            inherit entry problem;
            fix = "Write each `locked` entry as text such as \"spec.replicas\", as a list of names when a name has a dot, or as an attribute set with `path` and only the optional attributes `use`, `reason` or `from` (never both), `fix`, and `id`.";
          }
          // {
            id = "K6004";
          }
        )
      ) locked;

      toPath = p: if builtins.isString p then lib.splitString "." p else p;
      entries = map (
        e: if builtins.isAttrs e then e // { path = toPath e.path; } else { path = toPath e; }
      ) locked;
      # `reason` and `fix` are about a value at the path, so they do not
      # apply when an override replaces its parent.
      hits = builtins.concatMap (
        e:
        let
          shown = describe e.path;
        in
        if shown == null then
          [ ]
        else if !(e ? reason) || lib.hasAttrByPath e.path overrides then
          [ (e // { inherit shown; }) ]
        else
          lib.optional (lib.hasAttrByPath e.path base) (
            removeAttrs e [
              "reason"
              "fix"
            ]
            // {
              inherit shown;
            }
          )
      ) entries;
      # Entries that give the same cause share one problem.
      causes = lib.groupBy (
        e: builtins.toJSON (lib.getAttrs (builtins.filter (f: e ? ${f}) reservations.commonFields) e)
      ) hits;
      problems = lib.mapAttrsToList (
        _: group:
        let
          entry = builtins.head group;
        in
        reservations.refusal (
          {
            inherit option;
            subject = if option == null then "The overrides set" else "${option} overrides";
            shown = map (e: e.shown) group;
            cause =
              if entry ? reason || entry ? from then
                reservations.causeOf entry (builtins.length group)
              else
                "this package sets itself.";
            also = map (e: "To change ${lib.concatStringsSep "." e.path}, set ${e.use} instead.") (
              builtins.filter (e: e ? use) group
            );
          }
          // lib.optionalAttrs (entry ? fix) { inherit (entry) fix; }
          // lib.optionalAttrs (entry ? id) { inherit (entry) id; }
        )
        // {
          inherit object;
        }
      ) causes;
    in
    if invalid != [ ] then
      scopeFail invalid
    else if problems != [ ] then
      scopeFail (if builtins.length problems == 1 then builtins.head problems else problems)
    else
      builtins.seq scopeFail (lib.recursiveUpdate base overrides);
in
{
  inherit mergeGuarded;
}
