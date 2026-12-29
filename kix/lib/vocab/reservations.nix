# Shared rules of the helpers that merge a user option over values the
# package reserves (`kix.mergeGuarded`, `kix.mergeEnv`, and `kix.mergeArgs`):
# the fields of a reservation entry, its validation, and the refusal record.
# Each helper matches the user's value against its entries in its own way
# (attribute paths, variable names, or flags), so only these parts are shared.
# Not part of the `kix` set.
{ lib }:

let
  overlayHint = "To modify the built resource after the package's checks, use partsOverlays on the instance.";

  # The fields any reservation entry may set besides those that name what it
  # reserves.
  commonFields = [
    "reason"
    "from"
    "fix"
    "id"
  ];

  # Return what is wrong with the attributes of `entry`, an entry that may
  # also set `fields`, as a phrase that follows "it", or null.
  fieldProblem =
    fields: entry:
    let
      unknown = builtins.attrNames (removeAttrs entry (fields ++ commonFields));
    in
    if unknown != [ ] then
      "sets unknown attribute${lib.optionalString (builtins.length unknown != 1) "s"} ${
        lib.concatMapStringsSep ", " (k: "`${k}`") unknown
      }"
    else if entry ? reason && entry ? from then
      "sets both `reason` and `from`"
    else
      null;

  # Return what `fieldProblem` returns for an entry that must say why the
  # package keeps what it reserves.
  entryProblem =
    fields: entry:
    let
      problem = fieldProblem fields entry;
    in
    if problem == null && !(entry ? reason) && !(entry ? from) then
      "is missing `reason` or `from`"
    else
      problem;

  # Return the record that refuses `entry`, an entry `helper` cannot read
  # because of `problem` (from `entryProblem`). `fix` shows the entry forms
  # the helper takes.
  invalidEntry =
    {
      helper,
      entry,
      problem,
      fix,
    }:
    {
      message = "kix.${helper} received an invalid entry ${
        builtins.toJSON (if builtins.isFunction entry then "<function>" else entry)
      }: it ${problem}.";
      inherit fix;
    };

  # Return why the package keeps the `count` names an entry reserves, as the
  # end of a refusal's message.
  causeOf =
    entry: count:
    if entry ? reason then
      "this package does not accept: ${entry.reason}"
    else
      "${if count == 1 then "comes" else "come"} from ${entry.from}.";

  # Return the record that refuses a user value of `option` that sets the
  # reserved names `shown`. The message reads "<subject> <shown>, which
  # <cause>". Without `fix`, the fix tells the user to remove the names from
  # `option`. `also` adds sentences to the fix, and every fix ends with the
  # partsOverlays hint, because an overlay can still change what the package
  # reserves. A null `option` names no option.
  refusal =
    {
      option,
      subject ? "${option} sets",
      shown,
      cause,
      fix ? null,
      also ? [ ],
      id ? null,
    }:
    {
      inherit option;
      message = "${subject} ${lib.concatStringsSep ", " shown}, which ${cause}";
      fix = lib.concatStringsSep " " (
        [
          (
            if fix != null then
              fix
            else
              "Remove ${if builtins.length shown == 1 then "it" else "them"}${
                lib.optionalString (option != null) " from ${option}"
              }."
          )
        ]
        ++ also
        ++ [ overlayHint ]
      );
    }
    // lib.optionalAttrs (id != null) { inherit id; };
in
{
  inherit
    commonFields
    fieldProblem
    entryProblem
    invalidEntry
    causeOf
    refusal
    ;
}
