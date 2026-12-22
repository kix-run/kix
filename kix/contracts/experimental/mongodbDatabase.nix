# Define the MongoDB database contract
# (`kix.contracts.experimental.mongodbDatabase`): one database on a MongoDB
# replica set and a user that may use it, for a consumer that takes the
# `mongodbDatabase` dependency.
#
# A provider package (percona-mongodb-database) calls `check`, which requires
# every field. A consumer validates its dependency with `assertions`, so a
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
      shape = "true or false for whether clients must connect with TLS";
      test = builtins.isBool;
    };
    version = {
      required = false;
      shape = "the MongoDB version as dot-separated numbers, such as 8.0.38, or null when the provider cannot tell";
      test = v: v == null || (builtins.isString v && builtins.match "[0-9]+(\\.[0-9]+)*" v != null);
    };
  };
in
mkContract {
  name = "MongoDB database";
  alias = "mongodbDatabase";
  remedyNoun = "MongoDB database";
  inherit fields;

  helpers = {
    # Return the connection string of the database behind `dep`, for a
    # container that has the username and password in the environment
    # variables `usernameVar` and `passwordVar`. The kubelet expands the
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
        ++ lib.optional (out.tls or false) "tls=true";
      in
      "mongodb://$(${usernameVar}):$(${passwordVar})@${lib.concatStringsSep "," out.hosts}/${out.database}?${lib.concatStringsSep "&" parameters}";
  };
}
