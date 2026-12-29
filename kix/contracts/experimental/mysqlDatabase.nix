# Define the MySQL-protocol database contract
# (`kix.contracts.experimental.mysqlDatabase`): one database on a MariaDB or
# MySQL server and a user that may use it, for a consumer that takes the
# `mysqlDatabase` dependency.
#
# Both servers speak one protocol, and an application reaches them with the
# same drivers and the same settings, so one contract carries both. They
# differ in SQL features, system tables, and authentication plugins, and many
# applications support only one of them or only some versions. `server` and
# `version` are therefore required, and a consumer states what it supports
# with `helpers.accept`, which refuses any other server at build time.
#
# A provider package (mariadb-database) calls `check`, which requires every
# field. A consumer validates its dependency with `helpers.accept`, so a
# `kix.mkImport` standing for a server elsewhere publishes the required
# fields only.
{
  lib,
  mkContract,
  credentialsField,
  ...
}:
let
  inherit (import ../../lib/core/error.nix { inherit lib; }) fail;

  isNonEmptyString = v: builtins.isString v && v != "";

  # Versions and bounds are dot-separated numbers, so
  # `builtins.compareVersions` orders them.
  isVersion = v: builtins.isString v && builtins.match "[0-9]+(\\.[0-9]+)*" v != null;

  serverNames = {
    mariadb = "MariaDB";
    mysql = "MySQL";
  };

  fields = {
    host = {
      required = true;
      shape = "the host name that accepts writes, such as a Service FQDN or an RDS endpoint";
      test = isNonEmptyString;
    };
    # Kept as a string because consumers interpolate it into URLs and
    # environment variables.
    port = {
      required = true;
      shape = "the port as a string (pass an integer through toString)";
      test = v: builtins.isString v && builtins.match "[0-9]+" v != null;
    };
    database = {
      required = true;
      shape = "the database name, a string that is not empty";
      test = isNonEmptyString;
    };
    credentials = credentialsField {
      keys = [
        "username"
        "password"
      ];
    };
    server = {
      required = true;
      shape = "\"mariadb\" or \"mysql\", the software the server runs";
      test = v: builtins.isString v && serverNames ? ${v};
    };
    version = {
      required = true;
      shape = "the server's full version as dot-separated numbers, such as \"12.3.4\" or \"8.4.7\" (\"8.4\" counts as older than \"8.4.3\")";
      test = isVersion;
    };
    # Three words and not a boolean, because an application must know the
    # difference between a server that accepts TLS and one that insists on it.
    tls = {
      required = false;
      shape = "\"required\" when the server refuses a client without TLS, \"offered\" when it accepts both, or \"off\"";
      test =
        v:
        builtins.elem v [
          "required"
          "offered"
          "off"
        ];
    };
  };

  # Return the text of one accepted range, such as "MySQL 8.0 or later, below 9".
  rangeText =
    server: range:
    serverNames.${server}
    + lib.optionalString (range ? minVersion) " ${range.minVersion} or later"
    +
      lib.optionalString (range ? belowVersion)
        "${lib.optionalString (range ? minVersion) ","} below ${range.belowVersion}"
    + lib.optionalString (range ? source) " (${range.source})";

  inRange =
    range: version:
    (!(range ? minVersion) || builtins.compareVersions version range.minVersion >= 0)
    && (!(range ? belowVersion) || builtins.compareVersions version range.belowVersion < 0);

  # Return `servers`, or fail when a package author wrote it wrongly.
  checkServers =
    servers:
    let
      known = [
        "belowVersion"
        "minVersion"
        "source"
      ];
      rangeProblems =
        server: range:
        if !(serverNames ? ${server}) then
          [ "${server} is not a server it knows (mariadb or mysql)" ]
        else
          map (key: "${server}.${key} is not one of ${lib.concatStringsSep ", " known}") (
            lib.subtractLists known (builtins.attrNames range)
          )
          ++ map (key: "${server}.${key} is not dot-separated numbers such as \"8.0\"") (
            builtins.filter (key: range ? ${key} && !isVersion range.${key}) [
              "minVersion"
              "belowVersion"
            ]
          );
      problems =
        lib.optional (servers == { }) "no server is listed"
        ++ lib.concatLists (lib.mapAttrsToList rangeProblems servers);
    in
    if problems == [ ] then
      servers
    else
      fail {
        message = "mysqlDatabase.helpers.accept: ${lib.concatStringsSep "; " problems}.";
        fix = "List each server the application supports with its version range, such as { mysql = { minVersion = \"8.0\"; belowVersion = \"9\"; }; mariadb.minVersion = \"10.6\"; }.";
      };

  contract = mkContract {
    name = "MySQL database";
    alias = "mysqlDatabase";
    remedyNoun = "MariaDB or MySQL database";
    inherit fields;

    helpers = {
      # Return the `deps.mysqlDatabase` attrset for a consumer that supports
      # the servers in `servers`, an attrset keyed by "mariadb" and "mysql".
      # Each value may set `minVersion` (inclusive), `belowVersion`
      # (exclusive), and `source`, where the application states the range. A
      # server that is not listed is refused.
      accept =
        servers:
        let
          accepted = checkServers servers;
        in
        {
          inherit contract;
          assertions =
            dep:
            let
              found = contract.assertions dep;
              inherit (dep.out) server version;
              supported = accepted ? ${server} && inRange accepted.${server} version;
              provider = "${dep._meta.namespaceName or "?"}/${dep._meta.instanceName or "?"}";
            in
            if found != [ ] then
              found
            else
              lib.optional (!supported) {
                assertion = false;
                message = "the database from ${provider} is on ${serverNames.${server}} ${version}, which this package does not support. It supports ${lib.concatStringsSep " and " (lib.mapAttrsToList rangeText accepted)}.";
                fix = "Point this dependency at a database on a supported server. For a server outside Kix that kix.mkImport stands for, check that out.server and out.version name what it runs.";
              };
        };
    };
  };
in
contract
