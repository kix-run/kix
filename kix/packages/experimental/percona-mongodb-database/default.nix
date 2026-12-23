# percona-mongodb-database: one MongoDB database, and one user that may use it,
# on a `percona-mongodb-cluster` replica set. An application depends on this
# package, never on the replica set, whose own users administer every database.
#
# The user is stored in the application's database, and its roles cover that
# database only. MongoDB creates the database itself with the first write.
# The package creates the user with a Job rather than through the operator,
# whose `users` field sits in the replica set's own resource, which belongs
# to another instance.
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
#   mongodb (required)    a percona-mongodb-cluster instance.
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
#     package = packages.experimental.percona-mongodb-database;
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
# One instance per user: two instances that name the same user of the same
# database on one replica set fail the build, because each would set its own
# password. For a second login to a database, set `database` to its name and
# give `user` another value.
#
# After a restore: a restore brings back the applications' users and passwords
# from the time of the backup. Delete the bootstrap Job
# (`kubectl delete job <instance>-<namespace>-bootstrap -n <the replica set's
# namespace>`) and deploy again, so the Job sets the current password.
#
# `out` is the `mongodbDatabase` contract
# (`kix.contracts.experimental.mongodbDatabase`):
#   out.hosts         each member as host:port, with an edge to the Job, so an
#                     application starts after its user exists.
#   out.replicaSet    the replica set name.
#   out.database      the database name.
#   out.authSource    the database that holds the user: the same one.
#   out.credentials   the Secret with `username` and `password`.
#   out.tls           true: clients connect with TLS.
#   out.caCertificate the CA certificate clients check the server against.
#   out.parameters    empty: no further connection string parameters.
#   out.roles         the roles of the user.
#   out.version       the MongoDB version.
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
  # namespace. Kubernetes names hold no underscore, so `team-a` with `chat`
  # and `team` with `a-chat` give different names.
  defaultIdentifier = "${ns}_${name}";

  # Both go into a connection string without escaping. MongoDB allows a
  # database name fewer than 64 bytes.
  identifier = lib.types.strMatching "[A-Za-z0-9_][A-Za-z0-9_-]*";

  # Instances in different namespaces may share a name and a replica set, so
  # what this package puts beside the replica set carries its own namespace.
  serverSideName = "${name}-${ns}";
  jobName = "${serverSideName}-bootstrap";

  # Return a database or user name in the characters of a Kubernetes name.
  readable = value: lib.toLower (lib.replaceStrings [ "_" ] [ "-" ] value);
in
{
  meta = {
    name = "percona-mongodb-database";
    description = "A database and a user on a percona-mongodb-cluster MongoDB replica set, credentials in the consumer's namespace";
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
        fix = "Set database to another name, or remove it to use \"${defaultIdentifier}\".";
      }
      {
        # Kubernetes copies a Job's name into a label of its pods.
        assertion = builtins.stringLength jobName <= 63;
        message = "The Job that creates the MongoDB user would be named \"${jobName}\", which is ${toString (builtins.stringLength jobName)} characters. Kubernetes allows a Job at most 63.";
        fix = "Shorten the instance name, or use a shorter namespace name.";
      }
    ]
    # A default that is too long comes with a Job name that is, and the check
    # above covers both.
    ++
      map
        (option: {
          assertion = config.${option} == defaultIdentifier || builtins.stringLength config.${option} <= 63;
          inherit option;
          message = "${option} is \"${config.${option}}\", which is ${
            toString (builtins.stringLength config.${option})
          } characters. This package allows at most 63.";
          fix = "Set ${option} to a shorter name.";
        })
        [
          "database"
          "user"
        ];

  options = {
    database = lib.mkOption {
      type = identifier;
      default = defaultIdentifier;
      defaultText = lib.literalExpression ''"<namespace>_<instance>"'';
      description = "Database name, at most 63 characters. Defaults to the namespace and the instance name, joined by an underscore.";
    };

    user = lib.mkOption {
      type = identifier;
      default = defaultIdentifier;
      defaultText = lib.literalExpression ''"<namespace>_<instance>"'';
      description = "User to create in the database, at most 63 characters. Defaults to the namespace and the instance name, joined by an underscore. No other instance on the replica set may create the same user in the same database.";
    };

    roles = lib.mkOption {
      type = lib.types.nonEmptyListOf (
        lib.types.enum [
          "read"
          "readWrite"
          "dbAdmin"
          "dbOwner"
        ]
      );
      default = [ "readWrite" ];
      description = "MongoDB built-in roles the user gets on its database. An application package can ask for the roles it needs. The user then gets those roles and any you set here, but not the default. `readWrite` covers documents, collections, indexes, and change streams. `dbAdmin` adds `collMod`, profiling, and validation. `dbOwner` adds user management in the database.";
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
            message = "The mongodb dependency is not a percona-mongodb-cluster instance, so it has no administrator login (out.systemUsers) to create the user with.";
            fix = "Set deps.mongodb = ref.<namespace>.<instance> to a packages.experimental.percona-mongodb-cluster instance. If Kix does not run the MongoDB server, remove this instance and give the application a kix.mkImport with out.hosts, out.replicaSet, out.database, and out.credentials.";
          };
      backendScope = scope.forService mongodb;

      # An application's request and the cluster definition may name the same
      # role.
      roles = lib.unique config.roles;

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
            message = "The Secret \"${passwordSecret.out.name}\" (instance ${password._meta.namespaceName}/${password._meta.instanceName}) has no `username` key, and the application reads its username from that Secret.";
            fix = "Put the password in a packages.secret with a SOPS `source`, and Kix adds the username for you. To keep this Secret instead, do both of these: (1) Add the key `username` with the value \"${config.user}\" to the Secret, and add `username` to the `keys` of ${password._meta.namespaceName}/${password._meta.instanceName}. (2) Create a second Secret named \"${serverSideName}-bootstrap-password\" in namespace ${backendScope.namespaceName}, with the same password under the key `password`. The Job that creates the MongoDB user reads it there.";
          };

      labels = {
        "app.kubernetes.io/name" = "percona-mongodb-database";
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

      # Named after the user it creates, so that two instances that create the
      # same user of the same database on this replica set fail the build as
      # duplicates. The names are in it for the reader of that error, and the
      # hash tells apart names that differ only in case or underscores. Kix
      # accepts two objects with the same content, so the script starts with
      # the instance it belongs to.
      bootstrapFiles = backendScope.mkResource {
        apiVersion = "v1";
        kind = "ConfigMap";
        name = lib.concatStringsSep "-" [
          (builtins.unsafeDiscardStringContext server.clusterName)
          "user"
          (readable config.user)
          "of-database"
          (readable config.database)
          (builtins.substring 0 8 (builtins.hashString "sha256" "${config.database}/${config.user}"))
        ];
        inherit labels;
        data."bootstrap.js" = "// Kix instance ${ns}/${name}\n" + builtins.readFile ./bootstrap.js;
        data."ca.crt" = server.caCertificate;
      };

      bootstrapMount = kix.mount.configMap self.bootstrapFiles {
        name = "bootstrap";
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
          name = jobName;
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
                        MONGODB_CA_FILE = "${self.bootstrapMount.mountPath}/ca.crt";
                        ADMIN_USER = server.systemUsers.out.keyRef "MONGODB_USER_ADMIN_USER";
                        ADMIN_PASSWORD = server.systemUsers.out.keyRef "MONGODB_USER_ADMIN_PASSWORD";
                        DATABASE = config.database;
                        NEW_USER = config.user;
                        NEW_PASSWORD = self.bootstrapPassword.out.keyRef "password";
                        # The end of the script's message about a password it
                        # cannot use.
                        PASSWORD_FIX =
                          if fromSops then
                            "Change the password in the SOPS file of the instance ${password._meta.namespaceName}/${password._meta.instanceName}, and deploy again."
                          else
                            "Two Secrets hold this password under the key password: ${passwordSecret.out.name} in namespace ${ns}, and ${serverSideName}-bootstrap-password in namespace ${backendScope.namespaceName}. Put the same new password in both, and in the cluster definition if it sets the password there. Then deploy again.";
                        ROLES = builtins.toJSON roles;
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
          inherit (server)
            replicaSet
            version
            tls
            caCertificate
            ;
          parameters = { };
          inherit roles;
          inherit (config) database;
          authSource = config.database;
          credentials = self.credentials;
        };
      };
    };
}
