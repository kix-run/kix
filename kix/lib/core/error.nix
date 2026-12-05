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

  registry = import ../rules/registry.nix { inherit lib; };

  isPath = v: builtins.isString v && builtins.match ".*[[:space:]].*" v == null;

  # Return why `value` is not a valid `field`, or null. This function owns
  # the form of every field. `id` is a change record id. `rule` is a name
  # in the registry of findings (`rules/registry.nix`), or one of
  # `declared`, the full names of the warnings that the packages at hand
  # declare (`core/package-warnings.nix`). `option` is a path
  # in the instance's `config`, so it does not start with `config.`. A
  # dependency goes in `dependency`, and a package's `meta` is no setting of
  # the instance. `clusterOption` is a path in the cluster definition, and a
  # path into an instance goes in `option` or `dependency`. `object` names a
  # Kubernetes object by `kind`, `name`, and an optional `namespace`.
  fieldProblemWith =
    declared: field: value:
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
    else if field == "rule" && !(registry.entries ? ${text}) && !(declared ? ${text}) then
      "`rule` \"${text}\" is not a known finding name. ${
        lib.optionalString (
          registry.suggest registry.names text != null
        ) "${registry.suggest registry.names text} "
      }Use a name from \"Names of findings\" in the scorecard reference, or omit `rule`."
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
    declared: e:
    let
      r = if builtins.isString e then { message = e; } else e;
      given = lib.filterAttrs (_: v: v != null) r;
      problemOf = lib.mapAttrs (fieldProblemWith declared) given;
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
    declared: e:
    let
      checked = check declared e;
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
in
rec {
  inherit marker fields describe;

  # The registry of findings: every name a record's `rule` may hold.
  inherit registry;

  # Return why `value` is not a valid `field` of a record, or null.
  fieldProblem = fieldProblemWith { };

  # Return the text `failAll` throws for `errors`, for tests and for code
  # that shows an error without stopping.
  text =
    {
      errors,
      cluster ? null,
      # The warning names the cluster's packages declare, which an error
      # made from a package's warning carries in `rule`.
      packageWarnings ? { },
    }:
    render {
      errors = map (toRecord packageWarnings) errors;
      cluster = if cluster == null then null else plain cluster;
    };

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
  fail =
    e:
    throw (text {
      errors =
        if e == [ ] then
          throw "kix.fail needs at least one error."
        else if builtins.isList e then
          e
        else
          [ e ];
    });

  # Stop evaluation with every error in `errors` at once. `cluster` names the
  # cluster they belong to, or is null.
  failAll = args: throw (text args);

  # Return `scope.fail` for an instance: `fail` with `instance` set to
  # "<namespace>/<name>", and `package` to the id of the package it runs, on
  # every error that does not set them. `package` is null for a package
  # outside Kix's own set, and the errors then name none.
  failFor =
    {
      instance,
      package ? null,
    }:
    e:
    let
      fill = withDefaults { inherit instance package; };
    in
    fail (if builtins.isList e then map fill e else fill e);

  # Refuse a call to the library helper `helper` that passes `who`, and
  # name the form to use. `reason` says where the helper finds the instance
  # now, `fix` says what to pass instead, and `failWith` is the `fail` that
  # reports it.
  refuseWho =
    {
      helper,
      reason ? "It reads the instance and package from `scope`.",
      fix ? "Remove `who` and pass `inherit scope;`.",
      failWith ? fail,
    }:
    failWith {
      id = "K6417";
      message = "kix.${helper} no longer accepts `who`. ${reason}";
      inherit fix;
    };

  # Return the `fail` of the `scope` that the library helper `helper`
  # received. Refuse a call that passes `who`, and name the form to use.
  failOf =
    helper:
    { scope, who }:
    if who != null then
      refuseWho {
        inherit helper;
        failWith = if scope == null then fail else scope.fail;
      }
    else if scope == null then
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
      fail (
        r
        // {
          rule = null;
          message = "Warning sets `rule = \"${given}\"`, which is not a `library.*` warning name. Kix stopped evaluation. Warning message: ${
            if builtins.isString (r.message or null) then r.message else "(no message)"
          }";
          fix = "Omit `rule` (so Kix uses the default warning name), or set `rule` to a `library.*` name from \"Names of findings\" in the scorecard reference.";
        }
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
  # the same error `kix.fail` gives for it.
  warning = instance: warningFor { inherit instance; };

  # Return warning `w` as a record, with `instance` and `package` set unless
  # `w` sets them, as `failFor` does for an error.
  warningFor =
    {
      instance,
      package ? null,
      # The warning names the instance's package declares, by full name.
      packageWarnings ? { },
    }:
    w:
    let
      e = withDefaults { inherit instance package; } w;
      checked = check packageWarnings e;
    in
    if (e.rule or null) == null then
      fail (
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
      fail (
        e
        // {
          message = "Warning sets `rule = \"${checked.record.rule}\"`, which is not a `library.*` warning name. Kix stopped evaluation. Warning message: ${checked.record.message}";
          fix = "Omit `rule` (so Kix uses the default warning name), or set `rule` to a `library.*` name from \"Names of findings\" in the scorecard reference.";
        }
      )
    else if checked.problems == [ ] then
      checked.record
    else
      fail e;
}
