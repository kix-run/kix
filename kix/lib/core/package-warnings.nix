# Read the warning names a package declares, and give a package's warnings
# their names.
#
# A package declares each warning it may return under `meta.warnings`, as
# `<shortName> = { description; level ? "warning"; }`, and sets `meta.name`.
# The full name of a declared warning is `package.<meta.name>.<shortName>`.
# A cluster sets its level and its exceptions under that name, as for a
# name in `rules/registry.nix`.
{ lib }:
let
  errors = import ./error.nix { inherit lib; };
  inherit (errors) registry;

  defaultName = "library.packageWarning";

  levels = [
    "info"
    "warning"
    "error"
  ];

  quoted = lib.concatMapStringsSep ", " (n: "`${n}`");

  isPackageName = v: builtins.isString v && builtins.match "[a-z0-9]([a-z0-9-]*[a-z0-9])?" v != null;
  isShortName = v: builtins.match "[a-z][A-Za-z0-9]*" v != null;

  example = "meta.warnings.<shortName> = { description = \"...\"; level = \"warning\"; };";
in
rec {
  inherit defaultName;

  # Return what a package's `meta` declares, as `{ names; problems; }`.
  # `names` maps each full name to `{ name; short; level; description; }`
  # and holds only the entries that are well formed. `problems` lists what
  # is wrong with the rest, as `{ message; fix; }`.
  declarationsOf =
    packageMeta:
    let
      declared = packageMeta.warnings or { };
      packageName = packageMeta.name or null;
      nameGiven = packageMeta ? name;

      nameProblems =
        lib.optional (nameGiven && !(isPackageName packageName)) {
          message = "meta.name is ${builtins.toJSON packageName}, which is not a valid package name.";
          fix = "Set meta.name to lowercase letters, digits, and hyphens, starting and ending with a letter or digit, such as \"my-package\".";
        }
        ++ lib.optional (!nameGiven && builtins.isAttrs declared && declared != { }) {
          message = "meta.warnings declares ${quoted (builtins.attrNames declared)}, and the package sets no meta.name. Kix builds the full name of each warning from it, as `package.<meta.name>.<shortName>`.";
          fix = "Set meta.name to the package's name, such as \"my-package\".";
        };

      entryProblem =
        short: entry:
        let
          unknown =
            if builtins.isAttrs entry then
              lib.subtractLists [ "description" "level" ] (builtins.attrNames entry)
            else
              [ ];
          description = entry.description or null;
        in
        if !(isShortName short) then
          {
            message = "meta.warnings declares `${short}`, which is not a valid warning name.";
            fix = "Write the name in lowerCamelCase with letters and digits only, such as `diskTooSmall`.";
          }
        else if !builtins.isAttrs entry then
          {
            message = "meta.warnings.${short} has type `${builtins.typeOf entry}`, expected an attribute set.";
            fix = "Write `${example}`.";
          }
        else if unknown != [ ] then
          {
            message = "meta.warnings.${short} sets ${quoted unknown}, which Kix does not read.";
            fix = "Set only `description` and `level`.";
          }
        else if !builtins.isString description || builtins.match "[[:space:]]*" description != null then
          {
            message = "meta.warnings.${short} has no `description`.";
            fix = "Set `description` to one sentence that says what the warning reports.";
          }
        else if !(builtins.elem (entry.level or "warning") levels) then
          {
            message = "meta.warnings.${short}.level is ${builtins.toJSON entry.level}.";
            fix = "Set `level` to ${
              lib.concatMapStringsSep ", " (l: "\"${l}\"") levels
            }, or leave it out for \"warning\".";
          }
        else
          null;

      problemOf = if builtins.isAttrs declared then lib.mapAttrs entryProblem declared else { };
      good = lib.filterAttrs (short: _: problemOf.${short} == null) (
        if builtins.isAttrs declared then declared else { }
      );
    in
    {
      names = lib.optionalAttrs (isPackageName packageName) (
        lib.mapAttrs' (
          short: entry:
          lib.nameValuePair "package.${packageName}.${short}" {
            name = "package.${packageName}.${short}";
            inherit short;
            level = entry.level or "warning";
            inherit (entry) description;
          }
        ) good
      );
      problems =
        nameProblems
        ++ lib.optional (!builtins.isAttrs declared) {
          message = "meta.warnings has type `${builtins.typeOf declared}`, expected an attribute set.";
          fix = "Write `${example}`.";
        }
        ++ builtins.filter (p: p != null) (builtins.attrValues problemOf);
    };

  # Return a function that gives a warning of a package its name. `where`
  # is `{ instance; package ? null; }`, as `failFor` takes it, for the
  # error. `rule` on such a warning is one of the short names the package
  # declares, and the warning then takes the full name. A warning that sets
  # no `rule` takes the name every such warning shares. A `library.*` name
  # is left for `warningFor` to check.
  namer =
    where: packageMeta:
    let
      inherit (declarationsOf packageMeta) names;
      byShort = lib.mapAttrs' (_: e: lib.nameValuePair e.short e.name) names;
      shorts = builtins.attrNames byShort;
      failHere = errors.failFor where;
    in
    w:
    let
      r = if builtins.isString w then { message = w; } else w;
      rule = r.rule or null;
      near = if builtins.isString rule then registry.nearest shorts rule else null;
      message = if builtins.isString (r.message or null) then r.message else "(no message)";
    in
    if !builtins.isAttrs r then
      r
    else if rule == null then
      r // { rule = defaultName; }
    else if !builtins.isString rule || lib.hasPrefix "library." rule then
      r
    else if byShort ? ${rule} then
      r // { rule = byShort.${rule}; }
    else if lib.hasPrefix "package." rule then
      failHere {
        message = "Warning sets `rule = \"${rule}\"`. A package names its own warning by the short name it declares in meta.warnings, and Kix adds `package.<meta.name>.` to it. Kix stopped evaluation. Warning message: ${message}";
        fix =
          if shorts == [ ] then
            "Declare the warning in meta.warnings and set `rule` to its short name, or omit `rule`."
          else
            "Set `rule` to one of ${quoted shorts}, or omit `rule`.";
      }
    else if lib.hasInfix "." rule then
      r
    else
      failHere {
        message = "Warning sets `rule = \"${rule}\"`, which the package does not declare in meta.warnings. Kix stopped evaluation. Warning message: ${message}";
        fix =
          lib.optionalString (near != null) "Did you mean `${near}`? "
          + (
            if shorts == [ ] then
              "Declare it as `meta.warnings.${rule} = { description = \"...\"; };` and set meta.name, or omit `rule`."
            else
              "Declare it as `meta.warnings.${rule} = { description = \"...\"; };`, use one of ${quoted shorts}, or omit `rule`."
          );
      };

  # Collect the warning names the packages of a cluster declare. `packages`
  # lists `{ instance; meta; }` for every instance, where `instance` is
  # "<namespace>/<name>".
  #
  # Return `{ names; problems; }`. `names` maps each full name to its
  # declaration. `problems` holds one error record for each full name that
  # two packages declare with another description or level, because a
  # cluster's setting for the name would then cover two different warnings.
  collect =
    packages:
    let
      declared = builtins.concatMap (
        p: map (e: e // { inherit (p) instance; }) (builtins.attrValues (declarationsOf p.meta).names)
      ) packages;
      byName = builtins.groupBy (e: e.name) declared;
      same = a: b: a.level == b.level && a.description == b.description;
      conflicts = lib.filterAttrs (
        _: entries: builtins.any (e: !(same (builtins.head entries) e)) entries
      ) byName;
    in
    {
      names = lib.mapAttrs (_: entries: removeAttrs (builtins.head entries) [ "instance" ]) byName;
      problems = lib.mapAttrsToList (
        name: entries:
        let
          first = builtins.head entries;
          other = lib.findFirst (e: !(same first e)) first entries;
          show = e: "${e.instance} declares it at level `${e.level}` as \"${e.description}\"";
        in
        {
          message = "Two packages declare the warning `${name}` differently: ${show first}, and ${show other}. A setting for `${name}` in scorecard.levels or scorecard.exceptions would apply to both. Kix stopped the build.";
          fix = "Give one of the two packages another meta.name, or make the two declarations the same.";
        }
      ) conflicts;
    };
}
