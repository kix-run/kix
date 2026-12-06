# Define the PostgreSQL `database` contract for packages that answer the
# `database` alias and publish connection details on `root.out`
# (`kix.contracts.postgresDatabase`).
#
# Provider packages call `check`, which requires every field. Consumers
# validate their `database` dependency with `assertions`, which requires only
# the `required` fields so a `kix.mkImport` stand-in only needs to publish the
# connection fields.
#
# A consumer requests extensions with a version range, and the database
# server decides the installed version. This file is the one place that says
# what "in range" means: `inRange` for the build-time check, and `sqlCheck`
# for the same comparison in SQL, which `stackgres-database` runs after
# creating the extensions.
{
  lib,
  mkContract,
  credentialsField,
  ...
}:
let

  isString = builtins.isString;

  # Accept either a plain extension name or `{ name; version; }`.
  isExtension = e: isString e || (builtins.isAttrs e && isString (e.name or null));

  # Bounds and the versions they are compared with are dot-separated
  # integers, so Nix's `builtins.compareVersions` and SQL's comparison of
  # `int[]` values order them the same way. Both checks refuse a version of
  # any other form with the text of `incomparable`.
  versionPattern = "[0-9]+(\\.[0-9]+)*";
  isVersion = v: isString v && builtins.match versionPattern v != null;

  # Consumers read credentials via `keyRef "username"` and `keyRef "password"`.
  # Secrets with no declared `out.keys` (such as untracked secrets) pass
  # without key verification.
  credentialKeys = [
    "username"
    "password"
  ];

  fields = {
    host = {
      required = true;
      shape = "the PostgreSQL hostname, such as a Service FQDN or an RDS endpoint";
      test = isString;
    };
    # Kept as a string because consumers interpolate it into URLs and
    # environment variables.
    port = {
      required = true;
      shape = "the PostgreSQL port as a string (pass an integer through toString)";
      test = isString;
    };
    database = {
      required = true;
      shape = "the database name";
      test = isString;
    };
    credentials = credentialsField { keys = credentialKeys; };
    username = {
      required = false;
      shape = "the role name";
      test = isString;
    };
    extensions = {
      required = false;
      shape = "a list of extension names or { name; version; } attribute sets, with version included when known at build time";
      test = v: builtins.isList v && lib.all isExtension v;
    };
    tls = {
      required = false;
      shape = "true or false for whether PostgreSQL serves TLS, or null when the provider cannot tell";
      test = v: v == null || builtins.isBool v;
    };
  };

  nameOf = e: if isString e then e else e.name;

  # Return the text of a request's range, such as "at least 0.3 and below 2".
  rangeText =
    r:
    lib.concatStringsSep " and " (
      lib.optional (r ? minVersion) "at least ${r.minVersion}"
      ++ lib.optional (r ? belowVersion) "below ${r.belowVersion}"
    )
    + lib.optionalString (r ? source) " (${r.source})";

  ranged = r: r ? minVersion || r ? belowVersion;

  # Return the text that refuses a version of request `r` that is not
  # dot-separated integers, as the parts before and after the version.
  incomparable = r: {
    before = "extension ${r.name} has version ";
    after = ", which is not dot-separated numbers such as 1.1.1, so Kix cannot check whether it is ${rangeText r}.";
  };

  # Return whether version `v` satisfies request `r`.
  inRange =
    r: v:
    (!(r ? minVersion) || builtins.compareVersions v r.minVersion >= 0)
    && (!(r ? belowVersion) || builtins.compareVersions v r.belowVersion < 0);

  # Return `{ problems; requests; }` for a list of requests, each a name or
  # an attrset with `name` and optional `minVersion`, `belowVersion`, and
  # `source`. `requests` merges entries by name: the range is the
  # intersection of their ranges, and the sources are joined. `problems`
  # lists error records for a refused `version`, a malformed bound, and an
  # empty range.
  analyse =
    list:
    let
      entries = map (
        e:
        if isString e then
          { name = e; }
        else
          lib.filterAttrs (_: v: v != null) {
            inherit (e) name;
            version = e.version or null;
            minVersion = e.minVersion or null;
            belowVersion = e.belowVersion or null;
            source = e.source or null;
          }
      ) list;

      versionProblems = map (e: {
        id = "K5355";
        option = "extensions";
        message = "extension ${e.name} sets version = \"${e.version}\", which extension requests no longer accept. Extension requests only take a supported version range, because the database server chooses the installed version. Kix stopped the build.";
        fix = "Omit version to accept any version, or replace it with minVersion (inclusive) and/or belowVersion (exclusive), such as { name = \"${e.name}\"; minVersion = \"${e.version}\"; }. To set the installed version on the database instead, use extensionVersions on cnpg-database, extensions on stackgres-cluster, or out.extensions on kix.mkImport.";
      }) (builtins.filter (e: e ? version) entries);

      boundProblems = lib.concatMap (
        e:
        map
          (bound: {
            option = "extensions";
            message = "extension ${e.name} sets ${bound} = \"${e.${bound}}\", which is not dot-separated numbers. Kix stopped the build. Write it as dot-separated numbers without prefixes or suffixes, such as \"0.3\" or \"1.1.1\".";
          })
          (
            builtins.filter (bound: e ? ${bound} && !isVersion e.${bound}) [
              "minVersion"
              "belowVersion"
            ]
          )
      ) entries;

      merge =
        extName:
        let
          same = builtins.filter (e: e.name == extName) entries;
          pick =
            field: better:
            lib.foldl' (
              acc: e:
              if !(e ? ${field}) then
                acc
              else if acc == null || better (builtins.compareVersions e.${field} acc) then
                e.${field}
              else
                acc
            ) null same;
          sources = lib.unique (lib.concatMap (e: lib.optional (e ? source) e.source) same);
        in
        lib.filterAttrs (_: v: v != null) {
          name = extName;
          minVersion = pick "minVersion" (c: c > 0);
          belowVersion = pick "belowVersion" (c: c < 0);
          source = if sources == [ ] then null else lib.concatStringsSep "; " sources;
        };

      requests = map merge (lib.unique (map (e: e.name) entries));

      emptyProblems = map (r: {
        option = "extensions";
        message = "extension ${r.name} has conflicting version bounds that no version can satisfy: ${rangeText r}. Kix stopped the build.";
        fix = "If multiple applications share this database, use versions whose supported ${r.name} ranges overlap, or connect them to separate databases. Otherwise fix minVersion and belowVersion in extensions so minVersion is below belowVersion.";
      }) (builtins.filter (r: r ? minVersion && r ? belowVersion && !inRange r r.minVersion) requests);

      wellFormed = versionProblems == [ ] && boundProblems == [ ];
    in
    {
      problems = versionProblems ++ boundProblems ++ lib.optionals wellFormed emptyProblems;
      inherit requests;
    };

  # Return the versions in `published` (an `out.extensions` list) by name,
  # null where none is stated.
  publishedVersions =
    published:
    builtins.listToAttrs (
      map (e: lib.nameValuePair (nameOf e) (if isString e then null else e.version or null)) published
    );

  # Return an error record for each ranged request in `requests` (from
  # `analyse`) whose version `published` states outside its range, or in a
  # form the range cannot be compared with.
  outsideProblems =
    requests: published:
    let
      versions = publishedVersions published;
      stated = builtins.filter (r: (versions.${r.name} or null) != null && ranged r) requests;
    in
    map (
      r:
      let
        text = incomparable r;
      in
      {
        option = "extensions";
        message = text.before + versions.${r.name} + text.after;
        fix = "Write version as dot-separated numbers without suffixes, such as \"1.1.1\".";
      }
    ) (builtins.filter (r: !isVersion versions.${r.name}) stated)
    ++ map (r: {
      option = "extensions";
      message = "the database provides extension ${r.name} version ${versions.${r.name}}, which is outside the required range: ${rangeText r}. Kix stopped the build.";
      fix = "To change the extension version, update image and version in extensions on cnpg-cluster, update extensionVersions on cnpg-database (and image on cnpg-cluster if needed), or install a version in range on the server and update out.extensions on kix.mkImport. Otherwise, use an application version that supports version ${versions.${r.name}}.";
    }) (builtins.filter (r: isVersion versions.${r.name} && !inRange r versions.${r.name}) stated);

  # Return error records for `requests` that `published` does not serve: a
  # missing name, or a stated version out of range.
  servedProblems =
    requests: published:
    let
      versions = publishedVersions published;
      missing = builtins.filter (r: !(versions ? ${r.name})) requests;
    in
    lib.optional (missing != [ ]) {
      message = "the database does not provide every required PostgreSQL extension. Missing: ${
        lib.concatMapStringsSep ", " (r: r.name) missing
      } (out.extensions lists ${
        if published == [ ] then "none" else lib.concatMapStringsSep ", " nameOf published
      }). Kix stopped the build.";
      fix = "For an external database imported with kix.mkImport, install the missing extensions on the PostgreSQL server and add them to out.extensions. For a database managed by Kix, remove any override (such as lib.mkForce) that replaces its extensions list.";
    }
    ++ map (p: removeAttrs p [ "option" ]) (outsideProblems requests published);

  sqlString = s: "'" + lib.replaceStrings [ "'" ] [ "''" ] s + "'";
  # Return a RAISE format string that puts its one argument between
  # `before` and `after`. RAISE reads `%` as a placeholder, so the text
  # doubles its own.
  raiseFormat =
    before: after:
    let
      escape = lib.replaceStrings [ "%" ] [ "%%" ];
    in
    sqlString "${escape before}%${escape after}";
  sqlArray = v: "'{${lib.replaceStrings [ "." ] [ "," ] v}}'::int[]";

  # Return SQL that logs the installed version of each request in `requests`
  # (from `analyse`) and raises an error when a ranged one is outside its
  # range, or is not dot-separated numbers. Run it in the database after
  # CREATE EXTENSION.
  sqlCheck =
    requests:
    let
      checkOne =
        r:
        let
          v = "string_to_array(v, '.')::int[]";
          conditions =
            lib.optional (r ? minVersion) "${v} >= ${sqlArray r.minVersion}"
            ++ lib.optional (r ? belowVersion) "${v} < ${sqlArray r.belowVersion}";
        in
        ''
          SELECT extversion INTO v FROM pg_extension WHERE extname = ${sqlString r.name};
          RAISE NOTICE '%', format('extension %s is at version %s', ${sqlString r.name}, coalesce(v, '(not installed)'));
        ''
        + lib.optionalString (ranged r) ''
          IF v IS NULL OR v !~ '^${versionPattern}$' THEN
            RAISE EXCEPTION ${raiseFormat (incomparable r).before (incomparable r).after}, coalesce(v, '(not installed)');
          END IF;
          IF NOT (${lib.concatStringsSep " AND " conditions}) THEN
            RAISE EXCEPTION ${raiseFormat "extension ${r.name} is installed at version " ", which is outside the required range: ${rangeText r}. Use application versions that support this extension version, or install a version in range by setting version in extensions on the stackgres-cluster instance (using an extension repository that offers that version)."}, v;
          END IF;
        '';
    in
    ''
      DO $kix$
      DECLARE v text;
      BEGIN
      ${lib.concatMapStrings checkOne requests}END
      $kix$;
    '';

  # The option type of one entry of a provider's `extensions`: a name, or a
  # request with a range. `version` stays declared so that `analyse` can
  # refuse it by name.
  extensionRequest = lib.types.either lib.types.nonEmptyStr (
    lib.types.submodule {
      options = {
        name = lib.mkOption {
          type = lib.types.nonEmptyStr;
          description = "Extension name.";
        };
        minVersion = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Minimum accepted extension version (inclusive), written as dot-separated numbers such as \"0.3\".";
        };
        belowVersion = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Upper version bound (exclusive), written as dot-separated numbers such as \"2\". Installed versions must be lower than this value.";
        };
        source = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Where this version range comes from (for example, the upstream source file that defines it). Kix includes this text in version-mismatch errors.";
        };
        version = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          visible = false;
          description = "Removed. Setting version fails the build with [K5355]; use minVersion and belowVersion instead.";
        };
      };
    }
  );

  contract = mkContract {
    name = "Postgres database";
    alias = "database";
    inherit fields;

    helpers = {
      inherit extensionRequest sqlCheck;

      # The option type of an extension version stated on the server side,
      # such as a cnpg-database's `extensionVersions`.
      versionType = lib.types.strMatching versionPattern;

      # Return the requests in `list` merged by name, each
      # `{ name; minVersion?; belowVersion?; source?; }`. A provider renders
      # them, and reports problems in `list` with `requestAssertions`.
      requests = list: (analyse list).requests;

      # Return the assertions for a provider's `assertions` that refuse an
      # exact `version`, a malformed bound, or an empty range in `list`, and
      # a version that `published`, the provider's `out.extensions`, states
      # outside its range.
      requestAssertions =
        list: published:
        let
          result = analyse list;
        in
        map (p: { assertion = false; } // p) (
          if result.problems != [ ] then result.problems else outsideProblems result.requests published
        );

      # Return the `deps.database` attrset for a consumer that needs the
      # extensions in `list`: the `config.extensions` request, and
      # `assertions` that check the contract's fields, the request itself,
      # and, where the database publishes `out.extensions`, every requested
      # name and each stated version against its range.
      requestExtensions = list: {
        config.extensions = list;
        assertions =
          dep:
          let
            result = analyse list;
          in
          contract.assertions dep
          ++ map (p: { assertion = false; } // p) (
            if result.problems != [ ] then
              result.problems
            else
              lib.optionals (dep.out ? extensions) (servedProblems result.requests dep.out.extensions)
          );
      };
    };
  };
in
contract
