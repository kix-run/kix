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
  inherit (import ./util.nix { inherit lib; }) nearest;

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
          message = "meta.name is ${builtins.toJSON packageName}, which is not a valid package name. Kix stopped the build.";
          fix = "Set meta.name to lowercase letters, digits, and hyphens, starting and ending with a letter or digit, such as \"my-package\".";
        }
        # Checked whatever form `meta.warnings` has, so that a package with
        # both problems hears about both in one build.
        ++ lib.optional (!nameGiven && declared != { } && declared != [ ]) {
          message =
            if builtins.isAttrs declared then
              "meta.warnings declares ${quoted (builtins.attrNames declared)}, but meta.name is not set. Kix needs meta.name to form each full warning name (`package.<meta.name>.<shortName>`), so Kix stopped the build."
            else
              "meta.warnings is set, but meta.name is not set. Kix needs meta.name to form each full warning name (`package.<meta.name>.<shortName>`), so Kix stopped the build.";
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
            message = "meta.warnings declares `${short}`, which is not a valid warning name. Kix stopped the build.";
            fix = "Rename `${short}` to lowerCamelCase using letters and digits only, starting with a lowercase letter, such as `diskTooSmall`.";
          }
        else if !builtins.isAttrs entry then
          {
            message = "meta.warnings.${short} must be an attribute set, got `${builtins.typeOf entry}`. Kix stopped the build.";
            fix = "Set `meta.warnings.${short} = { description = \"...\"; level = \"warning\"; };`.";
          }
        else if unknown != [ ] then
          {
            message = "meta.warnings.${short} sets unknown ${
              if builtins.length unknown == 1 then "field" else "fields"
            } ${quoted unknown}. Allowed fields are `description` and `level`, so Kix stopped the build.";
            fix = "Remove ${quoted unknown} from meta.warnings.${short}, and set only `description` and optional `level`.";
          }
        else if !(entry ? description) then
          {
            message = "meta.warnings.${short} is missing `description`. Kix stopped the build.";
            fix = "Set meta.warnings.${short}.description to a non-empty string describing what the warning reports.";
          }
        else if !builtins.isString description then
          {
            message = "meta.warnings.${short}.description must be a string, got `${builtins.typeOf description}`. Kix stopped the build.";
            fix = "Set meta.warnings.${short}.description to a non-empty string describing what the warning reports.";
          }
        else if builtins.match "[[:space:]]*" description != null then
          {
            message = "meta.warnings.${short}.description cannot be empty. Kix stopped the build.";
            fix = "Set meta.warnings.${short}.description to a non-empty string describing what the warning reports.";
          }
        else if !(builtins.elem (entry.level or "warning") levels) then
          {
            message = "meta.warnings.${short}.level is ${builtins.toJSON entry.level}, which is not a valid built-in warning level. Kix stopped the build.";
            fix = "Set meta.warnings.${short}.level to \"info\", \"warning\", or \"error\", or omit `level` to default to \"warning\".";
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
          message = "meta.warnings must be an attribute set, got `${builtins.typeOf declared}`. Kix stopped the build.";
          fix = "Set `${example}`.";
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
      near = if builtins.isString rule then nearest shorts rule else null;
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
        message = "Warning sets `rule = \"${rule}\"`, which includes the `package.` prefix. Package warnings take the short name from meta.warnings, and Kix adds `package.<meta.name>.` automatically, so Kix stopped evaluation. Warning message: ${message}";
        fix =
          if !(packageMeta ? name) then
            "Declare the warning in meta.warnings, set meta.name, and set `rule` to the short name, or omit `rule`."
          else if shorts == [ ] then
            "Declare the warning in meta.warnings and set `rule` to its short name, or omit `rule`."
          else
            "Set `rule` to one of ${quoted shorts}, declare a new short name in meta.warnings, or omit `rule`.";
      }
    else if lib.hasInfix "." rule then
      r
    else
      failHere {
        message = "Warning sets `rule = \"${rule}\"`, which is not declared in meta.warnings. Kix stopped evaluation. Warning message: ${message}";
        fix =
          let
            declareStep =
              if isShortName rule then
                "Declare it as `meta.warnings.${rule} = { description = \"...\"; };`"
              else
                "Declare a lowerCamelCase short name in meta.warnings (letters and digits only, starting with a lowercase letter) and set `rule` to it";
          in
          lib.optionalString (near != null) "Did you mean `${near}`? "
          + (
            if !(packageMeta ? name) then
              "${declareStep} and set meta.name, or omit `rule`."
            else if shorts == [ ] then
              "${declareStep}, or omit `rule`."
            else
              "${declareStep}, set `rule` to one of ${quoted shorts}, or omit `rule`."
          );
      };

  # Collect the warning names the packages of a cluster declare. `packages`
  # lists `{ instance; meta; }` for every instance, where `instance` is
  # "<namespace>/<name>".
  #
  # Return `{ names; problems; }`. `names` maps each full name to its
  # declaration. `problems` holds one error record for each full name that
  # two packages declare with different levels, because the name then has
  # no one built-in level. Descriptions may differ, so that a rework of a
  # package can reword one.
  collect =
    packages:
    let
      declared = builtins.concatMap (
        p: map (e: e // { inherit (p) instance; }) (builtins.attrValues (declarationsOf p.meta).names)
      ) packages;
      byName = builtins.groupBy (e: e.name) declared;
      same = a: b: a.level == b.level;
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
          show = e: "${e.instance} declares level `${e.level}`";
        in
        {
          message = "Two packages in this cluster declare warning `${name}` with different levels: ${show first}, while ${show other}. A setting for `${name}` in `scorecard.levels` or `scorecard.exceptions` would apply to both, so Kix stopped the build.";
          fix = "Give one package a different `meta.name`, or give both declarations the same `level`.";
        }
      ) conflicts;
    };
}
