# psmdb-database: one MongoDB database, and one user that may use it, on a
# `psmdb-cluster` replica set. An application depends on this package, never
# on the replica set, whose own users administer every database.
#
# The user lives in the application's database, so it can log in to that
# database only. MongoDB creates the database itself with the first write.
#
# How it works:
#   1. `credentials`, a Secret in this (the application's) namespace with the
#      keys `username` and `password`.
#   2. `bootstrapPassword`, the same password in the replica set's namespace,
#      for the Job there.
#   3. `bootstrapJob`, in the replica set's namespace. It logs in as the
#      replica set's user administrator and creates the user, or gives an
#      existing user this password and these roles. It runs again when the
#      password, the roles, or the replica set change.
#
# Dependencies:
#   mongodb (required)    a psmdb-cluster instance.
#   password (required)   the user's password, a secret with the key
#                         `password` in this instance's namespace. Use only
#                         letters, digits, `.`, `_`, `~`, and `-`, because
#                         applications put it in a connection string as it is.
#                         The Job refuses any other character.
#
# Where the password comes from decides what the package renders:
#
# - A `packages.secret` with a SOPS `source`: the package renders the
#   Secrets in both namespaces from that file, and the deploy fills them.
# - Any other secret (such as `packages.secret-ref`): the package renders
#   neither. The dependency is the credentials Secret, so it must also hold
#   `username`, equal to `user`. The site writes the password into the replica
#   set's namespace too, as the Secret
#   `<instance>-<namespace>-bootstrap-password` with the key `password`, and
#   the deploy waits for it.
#
# Minimal instance, beside an app that takes the `mongodbDatabase` dependency:
#
#   chat-db = {
#     package = packages.experimental.psmdb-database;
#     deps.mongodb = ref.data.mongodb;
#     deps.password = ref.chat.chat-db-password;
#   };
#   chat-db-password = {
#     package = packages.secret;
#     config = {
#       source = ./secrets/chat-db.sops.yaml;   # holds `password`
#       keys = [ "password" ];
#     };
#   };
#
# Removing an instance leaves its database and its user on the replica set.
# Kix does not list the data as something the removal deletes.
#
# `out` is the `mongodbDatabase` contract
# (`kix.contracts.experimental.mongodbDatabase`):
#   out.hosts         each member as host:port, with an edge to the Job, so an
#                     application starts after its user exists.
#   out.replicaSet    the replica set name.
#   out.database      the database name.
#   out.authSource    the database that holds the user: the same one.
#   out.credentials   the Secret with `username` and `password`.
#   out.tls           whether clients must connect with TLS.
#   out.version       the MongoDB version.
#   and, beyond the contract, out.roles, the roles the user has on the
#   database.
#
# Limits: with a password that does not come from a SOPS file, a changed
# value does not run the Job again, because the build cannot see it. Delete
# the Job and deploy again to set the new password.
#
# root = the credentials Secret.

{
  scope,
  lib,
  kix,
}:
let
  name = scope.instanceName;
  ns = scope.namespaceName;

  contract = kix.contracts.experimental.mongodbDatabase;

  # A replica set is shared across namespaces, so the name carries the
  # namespace.
  defaultIdentifier = lib.replaceStrings [ "-" ] [ "_" ] "${ns}_${name}";

  # Both go into a connection string without escaping. MongoDB allows a
  # database name fewer than 64 bytes.
  identifier = lib.types.strMatching "[A-Za-z_][A-Za-z0-9_-]{0,62}";
in
{
  meta = {
    name = "psmdb-database";
    description = "A database and a user on a psmdb-cluster MongoDB replica set, credentials in the consumer's namespace";
    owner = "platform";
    lifecycle = "stateful";
    scope = "namespace";
    defaultAliases = [ contract.alias ];
  };

  assertions =
    { config, ... }:
    [
      {
        assertion =
          !(builtins.elem config.database [
            "admin"
            "config"
            "local"
          ]);
        option = "database";
        message = "database is \"${config.database}\", which MongoDB keeps for itself.";
        fix = "Choose another name, or remove the option to use \"${defaultIdentifier}\".";
      }
    ];

  options = {
    database = lib.mkOption {
      type = identifier;
      default = defaultIdentifier;
      defaultText = lib.literalExpression ''"<namespace>_<instance>", dashes as underscores'';
      description = "Database name, at most 63 characters. Defaults to the namespace and the instance name, joined by an underscore, with dashes as underscores.";
    };

    user = lib.mkOption {
      type = identifier;
      default = defaultIdentifier;
      defaultText = lib.literalExpression ''"<namespace>_<instance>", dashes as underscores'';
      description = "User to create in the database. Defaults to the namespace and the instance name, joined by an underscore, with dashes as underscores.";
    };

    roles = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "read"
          "readWrite"
          "dbAdmin"
          "dbOwner"
        ]
      );
      default = [ "readWrite" ];
      description = "MongoDB built-in roles the user gets on its database. `readWrite` covers documents, collections, indexes, and change streams. `dbAdmin` adds `collMod`, profiling, and validation. `dbOwner` adds user management in the database.";
    };

    image = kix.options.image {
      repository = "docker.io/percona/percona-server-mongodb";
      tag = "8.0.38-16";
      digest = "sha256:60ec65283ad2108622762910fc964ed4a2617efd05301c691dcb203a04566d97";
      description = "Image with `mongosh`, for the Job that creates the user.";
    };
  };

  build =
    {
      self,
      config,
      mongodb,
      password,
      ...
    }:
    let
      server =
        if mongodb.out ? systemUsers then
          mongodb.out
        else
          scope.fail {
            dependency = "mongodb";
            message = "The mongodb dependency has no out.systemUsers, so there is no login to create the user with. Only a psmdb-cluster instance has one.";
            fix = "Wire a psmdb-cluster instance with deps.mongodb = ref.<namespace>.<instance>. For a database on a server that Kix does not run, remove this instance and give the application a kix.mkImport with the fields of the mongodbDatabase contract.";
          };
      backendScope = scope.forService mongodb;
      # Instances in different namespaces may share a name and a replica
      # set, so what this package puts beside the replica set carries its
      # own namespace.
      serverSideName = "${name}-${ns}";

      passwordSecret = kix.contracts.secret.helpers.use {
        inherit scope;
        arg = "password";
        dep = password;
        keys = [ "password" ];
      };
      # With a SOPS file Kix decrypts the password itself, so it renders the
      # Secrets in both namespaces. Otherwise the site delivers both.
      sops = passwordSecret.out.sops or null;
      fromSops = sops != null;
      _usernameCheck =
        if fromSops || builtins.elem "username" (passwordSecret.out.keys or [ ]) then
          null
        else
          scope.fail {
            dependency = "password";
            message = "The password dependency is the Secret \"${passwordSecret.out.name}\", which Kix does not fill from a SOPS file. The application then reads its login from that Secret, and the Secret lists no `username` key.";
            fix = "Add `username` with the value \"${config.user}\" to that Secret and to its keys, or use a packages.secret with a SOPS source.";
          };

      labels = {
        "app.kubernetes.io/name" = "psmdb-database";
        "app.kubernetes.io/instance" = name;
      };
      secretMeta = {
        classification = "credential";
        rotationPolicy = "manual";
      };
    in
    builtins.seq _usernameCheck {
      credentials =
        if fromSops then
          scope.mkSecret {
            name = "${name}-credentials";
            keys = [
              "username"
              "password"
            ];
            stringData.username = config.user;
            plainKeys = [ "username" ];
            inherit (sops) source;
            inherit labels;
            meta = secretMeta;
          }
        else
          scope.mkSecretRef {
            name = passwordSecret.out.name;
            keys = [
              "username"
              "password"
            ];
          };

      bootstrapPassword =
        if fromSops then
          backendScope.mkSecret {
            name = "${serverSideName}-bootstrap-password";
            keys = [ "password" ];
            inherit (sops) source;
            inherit labels;
            meta = secretMeta;
          }
        else
          backendScope.mkSecretRef {
            name = "${serverSideName}-bootstrap-password";
            keys = [ "password" ];
          };

      bootstrapFiles = backendScope.mkResource {
        apiVersion = "v1";
        kind = "ConfigMap";
        name = "${serverSideName}-bootstrap";
        inherit labels;
        data."bootstrap.js" = builtins.readFile ./bootstrap.js;
      };

      bootstrapMount = kix.mount.configMap self.bootstrapFiles {
        mountPath = "/bootstrap";
        readOnly = true;
      };
      # mongosh writes its settings and a log under $HOME.
      homeMount = kix.mount.emptyDir {
        name = "home";
        mountPath = "/home/mongosh";
        sizeLimit = "64Mi";
      };

      bootstrapJob =
        {
          name = "${serverSideName}-bootstrap";
          inherit labels;
          spec = {
            backoffLimit = 10;
            template = {
              metadata = {
                inherit labels;
                # The Job reaches the replica set over the network, so this
                # runs it again when the replica set changes.
                annotations = lib.filterAttrs (_: v: v != null) {
                  "checksum/server" = server.contentHash or null;
                };
              };
              spec = {
                restartPolicy = "OnFailure";
                automountServiceAccountToken = false;
                enableServiceLinks = false;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = 1001;
                  runAsGroup = 1001;
                  fsGroup = 1001;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  (
                    {
                      name = "bootstrap";
                      image = kix.image.ref config.image;
                      command = [
                        "mongosh"
                        "--nodb"
                        "--quiet"
                        "--norc"
                        "/bootstrap/bootstrap.js"
                      ];
                      env = kix.mkEnvVars {
                        HOME = "/home/mongosh";
                        MONGODB_HOSTS = lib.concatStringsSep "," server.hosts;
                        MONGODB_REPLICA_SET = server.replicaSet;
                        ADMIN_USER = server.systemUsers.out.keyRef "MONGODB_USER_ADMIN_USER";
                        ADMIN_PASSWORD = server.systemUsers.out.keyRef "MONGODB_USER_ADMIN_PASSWORD";
                        DATABASE = config.database;
                        NEW_USER = config.user;
                        NEW_PASSWORD = self.bootstrapPassword.out.keyRef "password";
                        ROLES = builtins.toJSON config.roles;
                      };
                      resources = {
                        requests = {
                          cpu = "50m";
                          memory = "128Mi";
                        };
                        limits = {
                          cpu = "1";
                          memory = "512Mi";
                        };
                      };
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        capabilities.drop = [ "ALL" ];
                        readOnlyRootFilesystem = true;
                      };
                    }
                    // lib.optionalAttrs (config.image.pullPolicy != null) {
                      imagePullPolicy = config.image.pullPolicy;
                    }
                  )
                ];
              };
            };
          };
        }
        |> kix.withMounts [
          self.bootstrapMount
          self.homeMount
        ]
        |> backendScope.mkJob;

      root = {
        resource = self.credentials;
        # The login works once the Job has run, which is later than the
        # Secret exists.
        requires = [ self.bootstrapJob ];
        out = contract.check scope {
          hosts = map (scope.augmentEdge [ self.bootstrapJob ]) server.hosts;
          inherit (server) replicaSet version tls;
          inherit (config) database roles;
          authSource = config.database;
          credentials = self.credentials;
        };
      };
    };
}
