# Build the errors and warnings the Kix library gives a person to fix.
#
# An error and a warning are the same record. An error stops evaluation. A
# warning goes into the cluster's `diagnostics.warnings` and the build's
# `kix-warnings.json`, and the build goes on.
#
# A thrown error is plain text for a person, followed by one last line that
# starts with `kix-error/1 ` and holds the same errors as JSON. Kix reads that
# line and shows each error from its fields, without a stack trace. A person
# who runs Nix directly reads the text above it.
# `cli/kix-core/src/eval/library_record.rs` reads both the line and the
# warnings file, so change the two together.
#
# This file knows the form of each field, not the names a `rule` may hold.
# The registry of findings (`rules/registry.nix`) owns those names, so the
# code that takes records from packages and clusters passes its
# `ruleProblem` to the functions here. Without one, any `rule` passes, and
# a test checks the names the library writes in its own source.
{ lib }:
let
  marker = "kix-error/1 ";

  # The fields a record may set. Only `message` is required.
  fields = [
    "id"
    "rule"
    "instance"
    "package"
    "object"
    "option"
    "dependency"
    "clusterOption"
    "message"
    "fix"
  ];

  inherit (import ./util.nix { inherit lib; }) plain;

  # Accept any finding name.
  anyRule = _: null;

  isPath = v: builtins.isString v && builtins.match ".*[[:space:]].*" v == null;

  # Return why `value` is not a valid `field`, or null. This function owns
  # the form of every field. `id` is a change record id. `rule` is a name
  # that `ruleProblem` accepts: it returns why a name is unknown, or null.
  # `option` is a path in the instance's `config`, so it does not start
  # with `config.`. A dependency goes in `dependency`, and a package's
  # `meta` is no setting of the instance. `clusterOption` is a path in the cluster definition, and a
  # path into an instance goes in `option` or `dependency`. `object` names a
  # Kubernetes object by `kind`, `name`, and an optional `namespace`.
  fieldProblemWith =
    ruleProblem: field: value:
    let
      text = plain value;
      prefix = lib.findFirst (p: lib.hasPrefix "${p}." text) null [
        "config"
        "deps"
        "meta"
      ];
      objectKeys = [
        "kind"
        "name"
        "namespace"
      ];
    in
    if !(builtins.elem field fields) then
      "Unknown field `${field}`. Allowed fields: ${lib.concatMapStringsSep ", " (n: "`${n}`") fields}."
    else if field == "object" then
      if
        builtins.isAttrs value
        && value ? kind
        && value ? name
        && lib.subtractLists objectKeys (builtins.attrNames value) == [ ]
      then
        null
      else
        "`object` (${builtins.toJSON value}) must be an attribute set with `kind`, `name`, and optional `namespace`, such as `{ kind = \"Deployment\"; name = \"web\"; }`."
    else if builtins.isAttrs value || builtins.isList value then
      "`${field}` has type `${builtins.typeOf value}`, expected a string."
    else if field == "id" && builtins.match "K[0-9]{4}" text == null then
      "`id` \"${text}\" is not a change ID. Write `K` followed by four digits, such as `\"K0001\"`."
    else if field == "rule" && ruleProblem text != null then
      ruleProblem text
    else if
      builtins.elem field [
        "option"
        "clusterOption"
      ]
      && !(isPath text)
    then
      "`${field}` \"${text}\" contains whitespace. Write a dotted option path without spaces."
    else if field == "option" && prefix == "config" then
      "`option` \"${text}\" starts with `config.`. Drop the `config.` prefix and write `option = \"${lib.removePrefix "config." text}\"`."
    else if field == "option" && prefix == "deps" then
      "`option` \"${text}\" starts with `deps.`, which names a dependency. Use `dependency = \"${lib.removePrefix "deps." text}\"` instead."
    else if field == "option" && prefix == "meta" then
      "`option` \"${text}\" starts with `meta.`. Package `meta` fields cannot be set on an instance, so omit `option`."
    else if field == "dependency" && builtins.match "[A-Za-z_][A-Za-z0-9_'-]*" text == null then
      "`dependency` \"${text}\" is invalid. Write the dependency name from `deps` by itself, such as `\"database\"`."
    else if field == "clusterOption" && lib.hasPrefix "instances." text then
      "`clusterOption` \"${text}\" points into `instances.`. Set `instance` to `<namespace>/<name>`, and put the config path in `option` or the dependency name in `dependency`."
    else
      null;

  # Return `e` as `{ record; problems; }`. A string is the message. `record`
  # keeps the fields that pass `fieldProblem`, with string values, and
  # `problems` says why each other field was left out.
  check =
    ruleProblem: e:
    let
      r = if builtins.isString e then { message = e; } else e;
      given = lib.filterAttrs (_: v: v != null) r;
      problemOf = lib.mapAttrs (fieldProblemWith ruleProblem) given;
      good = lib.filterAttrs (n: _: problemOf.${n} == null) given;
    in
    if !builtins.isAttrs r then
      throw "kix.fail, scope.fail, and `warnings` expect a message string or an attribute set with `message`, got type `${builtins.typeOf r}`."
    else if !(given ? message) || problemOf.message != null then
      throw "An attribute set passed to kix.fail, scope.fail, or `warnings` must set `message` to a string."
    else
      {
        record = lib.mapAttrs (
          n: v:
          if n == "object" then lib.mapAttrs (_: plain) (lib.filterAttrs (_: x: x != null) v) else plain v
        ) good;
        problems = builtins.filter (p: p != null) (builtins.attrValues problemOf);
      };

  # Return `e` as an error record. A field in the wrong form is left out, and
  # the message says why, so one badly written error does not hide the
  # others it is reported with. Every caller treats such a field the same way.
  toRecord =
    ruleProblem: e:
    let
      checked = check ruleProblem e;
    in
    if checked.problems == [ ] then
      checked.record
    else
      checked.record
      // {
        message =
          checked.record.message
          + "\nKix omitted an invalid field from this diagnostic: "
          + lib.concatStringsSep " " checked.problems;
      };

  indent = prefix: text: lib.concatStringsSep "\n${prefix}" (lib.splitString "\n" text);

  objectText = o: "${o.kind} " + lib.optionalString (o ? namespace) "${o.namespace}/" + o.name;

  # Return the first line of a record for a person: the id, the name of the
  # finding, where, and the message.
  headline =
    r:
    let
      where =
        if r ? instance then
          r.instance + lib.optionalString (r ? package) " (${r.package})"
        else
          r.package or null;
    in
    lib.optionalString (r ? id) "[${r.id}] "
    + lib.optionalString (r ? rule) "${r.rule}: "
    + lib.optionalString (where != null) "${where}: "
    + r.message;

  # Return one record as text, its later lines indented by `prefix`.
  describe =
    prefix: r:
    indent prefix (
      headline r
      + lib.optionalString (r ? object) "\nObject: ${objectText r.object}"
      + lib.optionalString (r ? option) "\nOption: ${r.option}"
      + lib.optionalString (r ? dependency) "\nDependency: ${r.dependency}"
      + lib.optionalString (r ? clusterOption) "\nCluster option: ${r.clusterOption}"
      + lib.optionalString (r ? fix) "\nFix: ${r.fix}"
    );

  # Return the text a failure throws: the errors for a person, then the
  # marker line for Kix.
  render =
    { errors, cluster }:
    let
      count = builtins.length errors;
      text =
        if count == 1 && cluster == null then
          describe "" (builtins.head errors)
        else
          "${if cluster == null then "There are" else "cluster '${cluster}' has"} ${toString count} problem${
            lib.optionalString (count != 1) "s"
          }:"
          + lib.concatMapStrings (r: "\n  - ${describe "    " r}") errors;
      payload = {
        inherit errors;
      }
      // lib.optionalAttrs (cluster != null) { inherit cluster; };
    in
    "${text}\n${marker}${builtins.toJSON payload}";

  # Return error `e` as an attribute set, with each non-null field of
  # `defaults` set unless `e` sets it.
  withDefaults =
    defaults: e:
    lib.filterAttrs (_: v: v != null) defaults // (if builtins.isString e then { message = e; } else e);

  withInstance = instance: withDefaults { inherit instance; };

  textWith =
    ruleProblem:
    { errors, cluster }:
    render {
      errors = map (toRecord ruleProblem) errors;
      cluster = if cluster == null then null else plain cluster;
    };

  failWith =
    ruleProblem: e:
    throw (
      textWith ruleProblem {
        errors =
          if e == [ ] then
            throw "kix.fail needs at least one error."
          else if builtins.isList e then
            e
          else
            [ e ];
        cluster = null;
      }
    );

  # Stop evaluation for warning `r`, whose `rule` is `given`, a name that
  # the code raising the warning may not set. `message` is the warning's
  # message.
  refuseWarningName =
    failRecord: r: given: message:
    failRecord (
      r
      // {
        message = "Warning sets `rule = \"${given}\"`, which is not a `library.*` warning name. Kix stopped evaluation. Warning message: ${message}";
        fix = "Omit `rule` (so Kix uses the default warning name), or set `rule` to a `library.*` name from \"Names of findings\" in the scorecard reference.";
      }
    );
in
rec {
  inherit marker fields describe;

  # Return why `value` is not a valid `field` of a record, or null. Any
  # `rule` name passes.
  fieldProblem = fieldProblemWith anyRule;

  # Return the text `failAll` throws for `errors`, for tests and for code
  # that shows an error without stopping.
  text =
    {
      errors,
      cluster ? null,
      # Return why a `rule` name is unknown, or null. A record whose `rule`
      # it refuses keeps its other fields, and its message says why.
      ruleProblem ? anyRule,
    }:
    textWith ruleProblem { inherit errors cluster; };

  # Stop evaluation with an error for a person to fix. `e` is a message, or
  # `{ message; fix ? null; id ? null; rule ? null; instance ? null;
  # package ? null; object ? null; option ? null; dependency ? null;
  # clusterOption ? null; }`, or a list of them to report several at once.
  # `id` is the change record id, such as "K0001". `rule` is the name of the
  # finding, such as "validation.serviceAccountExists". `object` is the Kubernetes
  # object at fault, as `{ kind; name; namespace ? null; }`. The last three
  # name what to change.
  # `option` is a path in the instance's `config`, such as "tls.secretName".
  # `dependency` is the name of one of the instance's `deps`. `clusterOption`
  # is a path in the cluster definition, such as "cluster.domain".
  fail = failWith anyRule;

  # Return `fail` that also checks each `rule` name with `ruleProblem`, as
  # `text` does. `kix.fail` is this function with the registry's check.
  inherit failWith;

  # Stop evaluation with every error in `errors` at once. `cluster` names the
  # cluster they belong to, or is null. `ruleProblem` is as for `text`.
  failAll = args: throw (text args);

  # Return `scope.fail` for an instance: `fail` with `instance` set to
  # "<namespace>/<name>", and `package` to the id of the package it runs, on
  # every error that does not set them. `package` is null for a package
  # outside Kix's own set, and the errors then name none. `ruleProblem` is
  # as for `text`.
  failFor =
    {
      instance,
      package ? null,
      ruleProblem ? anyRule,
    }:
    e:
    let
      fill = withDefaults { inherit instance package; };
    in
    failWith ruleProblem (if builtins.isList e then map fill e else fill e);

  # Return the `fail` of the `scope` that the library helper `helper`
  # received, and refuse a call that passes no `scope`.
  failOf =
    helper: scope:
    if scope == null then
      fail {
        message = "kix.${helper} is missing `scope`. It needs `scope` to report the instance and package in errors.";
        fix = "Pass `inherit scope;`.";
      }
    else
      scope.fail;

  # Return the error record of a failed assertion: its fields without
  # `assertion`, with `instance` set unless it sets one.
  fromAssertion = instance: a: withInstance instance (removeAttrs a [ "assertion" ]);

  # Return warning `w` with `rule` set to `rule` unless it sets one. The
  # code that takes warnings from a hook a cluster adds calls this, because
  # a hook's author need not name a warning. A hook may set only a
  # `library.*` name. Any other name is refused here, so that no later step
  # reads it as the short name of a warning a package declares.
  named =
    rule: w:
    let
      r = if builtins.isString w then { message = w; } else w;
      given = if builtins.isAttrs r then r.rule or null else null;
    in
    if !builtins.isAttrs r then
      r
    else if given == null then
      r // { inherit rule; }
    else if builtins.isString given && !(lib.hasPrefix "library." given) then
      refuseWarningName fail (r // { rule = null; }) given (
        if builtins.isString (r.message or null) then r.message else "(no message)"
      )
    else
      r;

  # Return the library's own warnings `ws` unchanged. Each must set `rule`,
  # so that no later default hides a warning the library forgot to name.
  ownWarnings = map (
    w:
    if builtins.isAttrs w && (w.rule or null) != null then
      w
    else
      fail {
        message = "Internal error: Kix library warning is missing `rule`: ${
          if builtins.isString w then w else w.message or "(no message)"
        }";
        fix = "Set `rule` to a `library.*` name registered in `kix/lib/rules/registry.nix`.";
      }
  );

  # Return warning `w` as a record. `w` takes the fields `kix.fail` takes,
  # and must set `rule` to the name of the warning: one in the `library`
  # group, or one of the `packageWarnings` that `warningFor` takes.
  # `instance` is set unless `w` sets one, and may be null for a warning
  # about the whole cluster. A field in the wrong form stops evaluation with
  # the same error `kix.fail` gives for it. Any `rule` name passes the
  # field check, so the code that owns the names calls `warningFor` with
  # `ruleProblem` instead.
  warning = instance: warningFor { inherit instance; };

  # Return warning `w` as a record, with `instance` and `package` set unless
  # `w` sets them, as `failFor` does for an error.
  warningFor =
    {
      instance,
      package ? null,
      # The warning names the instance's package declares, by full name.
      packageWarnings ? { },
      # Return why a `rule` name is unknown, or null, as for `text`.
      ruleProblem ? anyRule,
    }:
    w:
    let
      e = withDefaults { inherit instance package; } w;
      checked = check ruleProblem e;
      failHere = failWith ruleProblem;
    in
    if (e.rule or null) == null then
      failHere (
        e
        // {
          message = "Warning is missing `rule`: ${checked.record.message}";
          fix = "Set `rule` on the warning to a `library.*` name from \"Names of findings\" in the scorecard reference.";
        }
      )
    else if
      checked.record ? rule
      && !(lib.hasPrefix "library." checked.record.rule)
      && !(packageWarnings ? ${checked.record.rule})
    then
      refuseWarningName failHere e checked.record.rule checked.record.message
    else if checked.problems == [ ] then
      checked.record
    else
      failHere e;
}
