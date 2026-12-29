# Define the MongoDB database contract
# (`kix.contracts.experimental.mongodbDatabase`): one database on a MongoDB
# replica set and a user that may use it, for a consumer that takes the
# `mongodbDatabase` dependency.
#
# A provider package (percona-mongodb-database) calls `check`, which requires
# every field. A consumer validates its dependency with `deps.<name>.contract`, so a
# `kix.mkImport` standing for a server elsewhere publishes the required
# fields only.
{
  lib,
  mkContract,
  credentialsField,
  ...
}:
let
  isNonEmptyString = v: builtins.isString v && v != "";
  isHost = v: builtins.isString v && builtins.match "[^][:space:],/@:]+:[0-9]+" v != null;
  # splitString keeps this safe for a bundle of many certificates, which a
  # regular expression over the whole text is not.
  contains = part: text: builtins.length (lib.splitString part text) > 1;
  isCertificate =
    v:
    builtins.isString v && contains "-----BEGIN CERTIFICATE-----" v && !(contains "PRIVATE KEY-----" v);

  # The connection string parameters that follow from other fields. MongoDB
  # drivers ignore the case of a parameter's name.
  ownedParameters = [
    "replicaset"
    "authsource"
    "tls"
    "ssl"
    "tlscafile"
  ];
  isParameter =
    name: value:
    builtins.match "[A-Za-z0-9]+" name != null
    && !(builtins.elem (lib.toLower name) ownedParameters)
    && builtins.isString value
    && builtins.match "[A-Za-z0-9._~:,-]+" value != null;

  fields = {
    # Every member, because a driver finds the primary by asking any member
    # it can reach.
    hosts = {
      required = true;
      shape = "a non-empty list with the address of each replica set member as host:port";
      test = v: builtins.isList v && v != [ ] && builtins.all isHost v;
    };
    database = {
      required = true;
      shape = "the database name, without spaces or any of / \\ . \" $ * < > : | ? % & #";
      # MongoDB refuses `/ \ . " $` and spaces in a database name, and on
      # Windows also `* < > : | ?`. `%`, `&`, and `#` would break a
      # connection string.
      test = v: isNonEmptyString v && builtins.match "[^[:space:]/\\.\"$*<>:|?%&#]+" v != null;
    };
    replicaSet = {
      required = true;
      shape = "the replica set name, a string that is not empty";
      test = isNonEmptyString;
    };
    credentials = credentialsField {
      keys = [
        "username"
        "password"
      ];
    };
    # MongoDB stores each user in one database, and a login names it.
    authSource = {
      required = false;
      shape = "the name of the database that holds the user, a string that is not empty (the database itself when absent)";
      test = isNonEmptyString;
    };
    tls = {
      required = false;
      shape = "true or false for whether clients connect with TLS";
      test = builtins.isBool;
    };
    # A certificate is public, so its text is here rather than in a Secret,
    # and a consumer in any namespace can read it at build time.
    caCertificate = {
      required = false;
      shape = "the PEM text of the CA certificates that clients check the server's certificate against, without a private key, or null for the certificate authorities the client's image trusts";
      test = v: v == null || isCertificate v;
    };
    parameters = {
      required = false;
      shape = "an attribute set of further connection string parameters, such as { retryWrites = \"false\"; }, with string values made of letters, digits, and any of . _ ~ : , -, and without replicaSet, authSource, tls, ssl, and tlsCAFile, which come from other fields";
      test = v: builtins.isAttrs v && builtins.all (n: isParameter n v.${n}) (builtins.attrNames v);
    };
    roles = {
      required = false;
      shape = "the MongoDB built-in roles the user has on the database, a list of strings";
      test = v: builtins.isList v && builtins.all isNonEmptyString v;
    };
    version = {
      required = false;
      shape = "the MongoDB version as dot-separated numbers, such as 8.0.38, or null when the provider cannot tell";
      test = v: v == null || (builtins.isString v && builtins.match "[0-9]+(\\.[0-9]+)*" v != null);
    };
  };

  # Where a consumer mounts the ConfigMap from `helpers.caConfigMap`.
  caDirectory = "/etc/mongodb-ca";

  # Return `roles` and the roles that `dbOwner` and `readWrite` include.
  impliedBy =
    roles:
    roles
    ++ lib.optionals (builtins.elem "dbOwner" roles) ownerRoles
    ++ lib.optional (builtins.elem "readWrite" roles) "read";
  ownerRoles = [
    "read"
    "readWrite"
    "dbAdmin"
    "userAdmin"
  ];

  contract = mkContract {
    name = "MongoDB database";
    alias = "mongodbDatabase";
    remedyNoun = "MongoDB database";
    inherit fields;
    extraProblems =
      out:
      lib.optional (
        (out.caCertificate or null) != null && (out.tls or false) != true
      ) "caCertificate is set while tls is not true, so no client would use it";

    helpers = {
      inherit caDirectory;

      # Return the ConfigMap with the CA certificate of the database behind
      # `dep` under the key `ca.crt`, or null when it publishes none. The
      # consumer returns it as a part and mounts it at `caDirectory` in each
      # container that reads the connection string.
      caConfigMap =
        { scope, dep }:
        if (dep.out.caCertificate or null) == null then
          null
        else
          scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "${scope.instanceName}-mongodb-ca";
            data."ca.crt" = dep.out.caCertificate;
          };

      # Ask the provider for a user with `roles`, for a consumer that needs
      # more than the provider's default. The consumer sets
      # `deps.mongodbDatabase = helpers.requestRoles [ ... ];`. The list
      # replaces the provider's default, so it names every role the consumer
      # needs. A provider that Kix does not run ignores the request. When it
      # publishes `roles`, the assertions check them.
      requestRoles = roles: {
        inherit contract;
        config.roles = roles;
        assertions =
          dep:
          let
            invalid = contract.assertions dep;
            missing = lib.subtractLists (impliedBy (dep.out.roles or roles)) roles;
          in
          # A field of the wrong type is reported on its own.
          if builtins.any (a: !a.assertion) invalid then
            invalid
          else
            invalid
            ++ lib.optional (missing != [ ]) {
              assertion = false;
              message = "This package needs the MongoDB roles ${lib.concatStringsSep ", " roles} on the database \"${dep.out.database}\", and the user in the mongodbDatabase dependency lacks ${lib.concatStringsSep ", " missing}.";
              fix = "For a kix.mkImport, give that user ${lib.concatStringsSep " and " missing} on the database in MongoDB, and set out.roles = [ ${
                lib.concatMapStringsSep " " (r: "\"${r}\"") (lib.unique (dep.out.roles ++ missing))
              } ]. For a packages.experimental.percona-mongodb-database instance, set config.roles to the same list.";
            };
      };

      # Return the connection string of the database behind `dep`, for a
      # container that has the username and password in the environment
      # variables `usernameVar` and `passwordVar`, and the ConfigMap from
      # `caConfigMap` mounted at `caDirectory`. The kubelet expands the
      # two `$(VAR)` references. It does not escape the values, so both must
      # be made of characters a URL takes as they are.
      connectionString =
        {
          dep,
          usernameVar,
          passwordVar,
        }:
        let
          inherit (dep) out;
          parameters = [
            "replicaSet=${out.replicaSet}"
            "authSource=${out.authSource or out.database}"
          ]
          ++ lib.optional (out.tls or false) "tls=true"
          ++ lib.optional ((out.caCertificate or null) != null) "tlsCAFile=${caDirectory}/ca.crt"
          ++ lib.mapAttrsToList (name: value: "${name}=${value}") (out.parameters or { });
        in
        "mongodb://$(${usernameVar}):$(${passwordVar})@${lib.concatStringsSep "," out.hosts}/${out.database}?${lib.concatStringsSep "&" parameters}";
    };
  };
in
contract
