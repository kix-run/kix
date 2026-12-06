# Tests for the extension requests of kix/contracts/stable/postgresDatabase.nix:
# requests merge by name into the intersection of their ranges, and the SQL
# check the stackgres-database bootstrap Job runs compares the same bounds
# as the build-time check.

{
  lib,
  kixlib,
  ...
}:

let
  helpers = kixlib.contracts.postgresDatabase.helpers;
in
{
  # Ranges for one name intersect: the higher minVersion and the lower
  # belowVersion win, and the sources join.
  postgres-extensions-requests-merge =
    let
      got = helpers.requests [
        "citext"
        {
          name = "vchord";
          minVersion = "0.3";
          belowVersion = "2";
          source = "a";
        }
        {
          name = "vchord";
          minVersion = "0.10";
          belowVersion = "1.5";
          source = "b";
        }
        { name = "citext"; }
      ];
    in
    got == [
      { name = "citext"; }
      {
        name = "vchord";
        minVersion = "0.10";
        belowVersion = "1.5";
        source = "a; b";
      }
    ]
    || throw "postgres extension requests merge: ${builtins.toJSON got}";

  # The SQL check logs every requested extension, compares a ranged one as
  # integer arrays, and doubles quotes and percent signs in the text it
  # raises.
  postgres-extensions-sql-check =
    let
      sql = helpers.sqlCheck (
        helpers.requests [
          "uuid-ossp"
          {
            name = "vchord";
            minVersion = "0.3";
            belowVersion = "2";
            source = "Immich's 100% range";
          }
        ]
      );
      has = needle: lib.hasInfix needle sql;
    in
    (
      has "WHERE extname = 'uuid-ossp';"
      && has "WHERE extname = 'vchord';"
      && has "string_to_array(v, '.')::int[] >= '{0,3}'::int[] AND string_to_array(v, '.')::int[] < '{2}'::int[]"
      && has "(Immich''s 100%% range)"
      && has "'extension vchord has version %, which is not dot-separated numbers such as 1.1.1, so Kix cannot check whether it is at least 0.3 and below 2 (Immich''s 100%% range).'"
      && builtins.length (lib.splitString "RAISE EXCEPTION" sql) == 3
    )
    || throw "postgres extension SQL check: ${sql}";
}
