# mariadb-database: one database on a `mariadb-cluster`, and one user that may
# use it. An application depends on this package, never on the server, whose
# own login is root.
#
# How it works:
#   1. `credentials`, a Secret in this (the application's) namespace with the
#      keys `username` and `password`.
#   2. `userPassword`, the same password in the server's namespace, where
#      mariadb-operator reads it.
#   3. `database`, `user`, and `grant`, a Database, a User, and a Grant in the
#      server's namespace. The operator creates each on the primary, and
#      replication copies them to the replicas.
#
# Dependencies:
#   mariadb (required)          a mariadb-cluster instance.
#   mariadbOperator (required)  the mariadb-operator instance that runs it.
#   password (required)         the user's password, a secret with the key
#                               `password` in this instance's namespace. The
#                               operator writes it into SQL without escaping
#                               it, and many applications put it into a URL
#                               as it is, so use only letters, digits, `.`,
#                               `_`, `~`, and `-`.
#
# Where the password comes from decides what the package renders:
#
# - A `packages.secret` with a SOPS `source`: the package renders the
#   Secrets in both namespaces from that file, and the deploy fills them.
# - Any other secret (such as `packages.secret-ref`): the package renders
#   neither. The dependency is the credentials Secret, so it must also hold
#   `username`, equal to `user`. The site writes the password into the
#   server's namespace too, as the Secret `<instance>-<namespace>-password`
#   with the key `password`, and the deploy waits for it. Give that Secret the
#   label `k8s.mariadb.com/watch: ""`, so that the operator sets a changed
#   password at once. Without the label it takes up to 11 hours.
#
# Minimal instance, beside an app that takes the `mysqlDatabase` dependency:
#
#   shop-db = {
#     package = packages.experimental.mariadb-database;
#     deps.mariadb = ref.data.mariadb;
#     deps.password = ref.shop.shop-db-password;
#   };
#   shop-db-password = {
#     package = packages.secret;
#     config = {
#       source = ./secrets/shop-db.sops.yaml;   # holds `password`
#       keys = [ "password" ];
#     };
#   };
#
# Removing an instance leaves its database and data on the server
# (cleanupPolicy Skip on the Database). The user and its privileges are
# dropped, so its password stops working. A new instance with the same
# `database` finds the data again. A view, trigger, or stored procedure whose
# DEFINER is the dropped user fails until a user of that name exists again.
#
# A new value of `database` or `user` creates a new, empty database or a new
# user. The old database stays with its data. `characterSet` and `collate`
# cannot change: the operator's webhook refuses it. Use ALTER DATABASE in the
# database for new tables, and CONVERT TO CHARACTER SET for each old one.
#
# One instance per database and per user: two instances that name the same one
# on one server fail the build.
#
# After a restore into a new mariadb-cluster: point `deps.mariadb` at it. The
# operator finds the database there and sets the current password.
#
# `out` is the `mysqlDatabase` contract
# (`kix.contracts.experimental.mysqlDatabase`):
#   out.host          the server's Service that accepts writes, with an edge to
#                     the Grant, so an application starts after its user works.
#   out.port          the port, as a string.
#   out.database      the database name.
#   out.credentials   the Secret with `username` and `password`.
#   out.server        `mariadb`.
#   out.version       the MariaDB version.
#   out.tls           `required` when the server or `requireTLS` refuses a
#                     client without TLS, otherwise `offered`.
#
# Escape hatch: the instance's `partsOverlays`.
#
# Limits: the operator sets passwords and creates users only while every
# server of the MariaDB is ready. It checks its objects against the server
# again every 10 to 11 hours, so a user someone drops by hand comes back
# after that time.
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

  contract = kix.contracts.experimental.mysqlDatabase;

  # A server is shared across namespaces, so the name carries the namespace.
  # Kubernetes names hold no underscore, so `team-a` with `shop` and `team`
  # with `a-shop` give different names.
  defaultIdentifier = "${ns}_${name}";

  # These go into SQL, and into connection strings, without escaping.
  identifier = lib.types.strMatching "[A-Za-z0-9_][A-Za-z0-9_-]*";
  # MariaDB's limit for a database name. A user name may be longer, but one
  # limit is easier to remember.
  maxLength = 64;

  serverSideName = "${name}-${ns}";

  reservedDatabases = [
    "information_schema"
    "mysql"
    "performance_schema"
    "sys"
  ];
  # Users that MariaDB, its image, mariadb-operator, or mariadb-cluster
  # creates. A User object would take them over.
  reservedUsers = [
    "healthcheck"
    "mariadb"
    "metrics_exporter"
    "mysql"
    "public"
    "repl"
    "root"
  ];

  # Return a name for the object that stands for the database or user
  # `value`. Two instances that name the same one build two objects of one
  # name, which fails the build. The readable part is for the reader of that
  # error, and the hash tells apart names that differ only in case or
  # underscores.
  objectName =
    server: what: value:
    lib.concatStringsSep "-" [
      (builtins.unsafeDiscardStringContext server)
      what
      (lib.removePrefix "-" (lib.toLower (lib.replaceStrings [ "_" ] [ "-" ] value)))
      (builtins.substring 0 8 (builtins.hashString "sha256" value))
    ];
in
{
  meta = {
    name = "mariadb-database";
    description = "A database and a user on a mariadb-cluster MariaDB server, credentials in the consumer's namespace";
    owner = "platform";
    lifecycle = "stateful";
    scope = "namespace";
    defaultAliases = [ contract.alias ];
  };

  assertions =
    { config, ... }:
    [
      {
        assertion = !builtins.elem (lib.toLower config.database) reservedDatabases;
        option = "database";
        message = "database is \"${config.database}\", which MariaDB keeps for itself.";
        fix = "Set database to another name, or remove it to use \"${defaultIdentifier}\".";
      }
      {
        assertion = !builtins.elem (lib.toLower config.user) reservedUsers;
        option = "user";
        message = "user is \"${config.user}\", a name that MariaDB or mariadb-operator uses for a user of its own.";
        fix = "Set user to another name, or remove it to use \"${defaultIdentifier}\".";
      }
    ]
    ++
      map
        (option: {
          assertion = builtins.stringLength config.${option} <= maxLength;
          inherit option;
          message = "${option} is \"${config.${option}}\", which is ${
            toString (builtins.stringLength config.${option})
          } characters. MariaDB allows a database name at most ${toString maxLength}, and this package uses the same limit for the user.";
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
      description = "Database name, at most 64 characters. Defaults to the namespace and the instance name, joined by an underscore. A new name creates a new, empty database and leaves the old one on the server.";
    };

    user = lib.mkOption {
      type = identifier;
      default = defaultIdentifier;
      defaultText = lib.literalExpression ''"<namespace>_<instance>"'';
      description = "User to create, at most 64 characters. Defaults to the namespace and the instance name, joined by an underscore. No other instance on the server may create the same user.";
    };

    characterSet = lib.mkOption {
      type = lib.types.strMatching "[a-z0-9]+";
      default = "utf8mb4";
      description = "Default character set of the database (`spec.characterSet`). It cannot change after the first deploy.";
    };

    collate = lib.mkOption {
      type = lib.types.strMatching "[a-z0-9_]+";
      default = "utf8mb4_unicode_ci";
      description = "Default collation of the database (`spec.collate`). `utf8mb4_unicode_ci` exists in every supported MariaDB and MySQL version, so a dump loads on either. It cannot change after the first deploy.";
    };

    privileges = lib.mkOption {
      type = lib.types.nonEmptyListOf (lib.types.strMatching "[A-Z]+( [A-Z]+)*");
      default = [ "ALL PRIVILEGES" ];
      example = [
        "SELECT"
        "INSERT"
        "UPDATE"
        "DELETE"
      ];
      description = "Privileges the user gets on every table of its database (`spec.privileges` of the Grant). The operator revokes a privilege you remove from the list. The user gets nothing on other databases.";
    };

    maxUserConnections = lib.mkOption {
      type = lib.types.ints.positive;
      default = 100;
      description = "Connections the user may have open at once (`spec.maxUserConnections`). A server accepts 151 in total by default (`max_connections`).";
    };

    requireTLS = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Refuse this user a connection without TLS (`spec.require.ssl`). The application must then be configured for TLS. A change creates the user again, and new connections fail for a few seconds.";
    };
  };

  build =
    {
      self,
      config,
      mariadb,
      mariadbOperator,
      password,
      ...
    }:
    let
      server =
        if mariadb.out ? clusterName then
          mariadb.out
        else
          scope.fail {
            dependency = "mariadb";
            message = "The mariadb dependency is not a mariadb-cluster instance, so Kix does not know which MariaDB resource to create the database on (out.clusterName).";
            fix = "Set deps.mariadb = ref.<namespace>.<instance> to a packages.experimental.mariadb-cluster instance. If Kix does not run the server, remove this instance and give the application a kix.mkImport with out.host, out.port, out.database, out.credentials, out.server, and out.version.";
          };
      crds =
        if mariadbOperator.out ? operandSelectors then
          mariadbOperator.out.crds
        else
          scope.fail {
            dependency = "mariadbOperator";
            message = "The mariadbOperator dependency is not a mariadb-operator instance (for example, because it uses kix.mkImport), so Kix cannot create the Database, User, and Grant resources.";
            fix = "Set deps.mariadbOperator = ref.<namespace>.<instance> to a packages.experimental.mariadb-operator instance.";
          };
      backendScope = scope.forService mariadb;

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
      passwordInstance = "${password._meta.namespaceName or ns}/${password._meta.instanceName or "?"}";
      _usernameCheck =
        if fromSops || builtins.elem "username" (passwordSecret.out.keys or [ ]) then
          null
        else
          scope.fail {
            dependency = "password";
            message = "The Secret \"${passwordSecret.out.name}\" (instance ${passwordInstance}) has no `username` key, and the application reads its username from that Secret.";
            fix = "Put the password in a packages.secret with a SOPS `source`, and Kix adds the username for you. To keep this Secret instead, do both of these: (1) Add the key `username` with the value \"${config.user}\" to the Secret, and add `username` to the `keys` of ${passwordInstance}. (2) Create a second Secret named \"${serverSideName}-password\" in namespace ${backendScope.namespaceName}, with the same password under the key `password` and the label k8s.mariadb.com/watch: \"\".";
          };

      labels = {
        "app.kubernetes.io/name" = "mariadb-database";
        "app.kubernetes.io/instance" = name;
      };
      # Kix accepts two objects with the same content, so the objects say
      # which instance they belong to.
      annotations."mariadb-database.kix.run/instance" = "${ns}/${name}";
      secretMeta = {
        classification = "credential";
        rotationPolicy = "manual";
      };
      mariaDbRef.name = server.clusterName;
      userObject = objectName server.clusterName "user" config.user;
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

      userPassword =
        if fromSops then
          backendScope.mkSecret {
            name = "${serverSideName}-password";
            keys = [ "password" ];
            inherit (sops) source;
            # The operator watches Secrets with this label and sets a changed
            # password at once.
            labels = labels // {
              "k8s.mariadb.com/watch" = "";
            };
            meta = secretMeta;
          }
        else
          backendScope.mkSecretRef {
            name = "${serverSideName}-password";
            keys = [ "password" ];
          };

      database = backendScope.mkCR crds.Database {
        name = objectName server.clusterName "database" config.database;
        inherit labels annotations;
        spec = {
          inherit mariaDbRef;
          name = config.database;
          inherit (config) characterSet;
          inherit (config) collate;
          # The operator's default, Delete, drops the database with its data.
          cleanupPolicy = "Skip";
        };
      };

      user = backendScope.mkCR crds.User {
        name = userObject;
        inherit labels annotations;
        spec = {
          inherit mariaDbRef;
          name = config.user;
          host = "%";
          passwordSecretKeyRef = {
            inherit (self.userPassword.out) name;
            key = "password";
          };
          inherit (config) maxUserConnections;
          cleanupPolicy = "Delete";
        }
        // lib.optionalAttrs config.requireTLS { require.ssl = true; };
      };

      grant = backendScope.mkCR crds.Grant {
        name = userObject;
        inherit labels;
        annotations = annotations // {
          # A change of requireTLS creates the user again, without privileges.
          # A changed annotation makes the operator grant them again.
          "mariadb-database.kix.run/require-tls" = lib.boolToString config.requireTLS;
        };
        # The user must exist before the operator can grant it anything.
        requires = [
          self.database
          self.user
        ];
        spec = {
          inherit mariaDbRef;
          # In GRANT, an underscore in a database name matches any character,
          # and the operator does not escape it (escapeWildcard in
          # pkg/sql/sql.go upstream). The user of `a_b` could then read `a-b`.
          database = lib.replaceStrings [ "_" ] [ "\\_" ] config.database;
          table = "*";
          username = config.user;
          host = "%";
          inherit (config) privileges;
          cleanupPolicy = "Delete";
        };
      };

      root = {
        resource = self.credentials;
        # The login works once the Grant is ready, which is later than the
        # Secret exists.
        requires = [ self.grant ];
        out = contract.check scope {
          # A consumer of out.host waits for its login too.
          host = scope.augmentEdge [ self.grant ] server.host;
          inherit (server) port;
          inherit (config) database;
          credentials = self.credentials;
          server = "mariadb";
          inherit (server) version;
          tls = if config.requireTLS then "required" else server.tls;
        };
      };
    };
}
