# cnpg-database: a PostgreSQL role and database for one application,
# created on a CloudNativePG cluster.
#
# The package creates a credentials Secret in its own namespace, the
# consumer's (keys `username`, `password`, `database`, `host`, `port`), and
# in the cluster's namespace a kubernetes.io/basic-auth Secret with the
# role's name and password, a DatabaseRole for the role, and a Database
# owned by it with the requested extensions. The instance manager on the
# primary creates and updates the role and the database; when the Secret's
# password changes, it sets the new one. Without a `password` dependency,
# CloudNativePG writes the one Secret itself ("Where the password comes
# from", below).
#
# The app depends on this instance rather than on the cluster: a Secret is
# readable only in its own namespace, and CloudNativePG reads a role's
# password, a DatabaseRole, and a Database only in the Cluster's namespace.
#
# Dependencies:
#   postgres (required)      a cnpg-cluster, or a cnpg-pooler in front of
#                            one. The package reads its Service and its
#                            Cluster's name, so an import without
#                            out.clusterName is refused. With a pooler,
#                            `out.host` is the pooler's Service and the
#                            role and database are created on its
#                            Cluster.
#   cnpgOperator (required)  the cnpg-operator whose DatabaseRole and
#                            Database handles the package builds from.
#   password (optional)      the role's password, a secret with the key
#                            `password` (kix.contracts.secret), in this
#                            instance's namespace. Required when this
#                            instance is outside the cluster's namespace.
#
# Where the password comes from decides what the package renders:
#
# - No `password` dependency, in the cluster's namespace: CloudNativePG
#   makes the password and writes it to a Secret, so nobody else needs to
#   hold it. The package renders no Secret. For the owner of the database
#   that the cluster creates at bootstrap (`app` by default), that is the
#   `<cluster>-app` Secret, and the package renders no DatabaseRole either.
#   For any other `user`, the DatabaseRole asks for a generated password,
#   which the operator writes to `<namespace>-<instance>-password`. The
#   operator deletes that Secret with the DatabaseRole. The API server
#   refuses to take the generated password off a DatabaseRole, so to give
#   such a role a `password` dependency later, delete the DatabaseRole
#   first. The role and its database stay.
# - A `packages.secret` with a SOPS `source`: the package renders the
#   credentials Secret and the role's password Secret in the cluster's
#   namespace from that file, and the deploy fills both.
# - Any other secret (`packages.secret-ref`, `packages.experimental.external-secret`,
#   a site's own source package): the package renders neither. The
#   dependency is the credentials Secret, so it must also hold `username`,
#   equal to `user`. The site writes the role's password into the cluster's
#   namespace too, as the kubernetes.io/basic-auth Secret
#   `<namespace>-<instance>-role` with the keys `username` (equal to `user`)
#   and `password`, and the deploy waits for it.
#
# Minimal instance, beside an app that takes deps.database:
#
#   app-db = {
#     package = packages.experimental.cnpg-database;
#     deps.password = ref.apps.app-db-password;
#   };
#   app-db-password = {
#     package = packages.secret;
#     config = {
#       source = ./secrets/app-db.yaml;   # holds `password`
#       keys = [ "password" ];
#     };
#   };
#
# A consumer reads the same `out` as from stackgres-database:
#
#   env = kix.mkEnvVars {
#     DB_HOST = database.out.host;
#     DB_PORT = database.out.port;
#     DB_NAME = database.out.database;
#   } ++ database.out.credentials.out.mkEnv {
#     DB_USER = "username";
#     DB_PASSWORD = "password";
#   };
#
# `out`:
#   out.host, out.port      the postgres dependency's Service: the
#                           cluster's -rw Service, or the pooler's. They
#                           carry the Database, so a consumer's workload
#                           waits until the operator reports it applied
#                           and gets network policy to that Service's
#                           pods.
#   out.database            the database name.
#   out.username            the role name.
#   out.extensions          the requested extension names, as
#                           `{ name; version; }` where `extensionVersions`
#                           or the cluster's `extensions` states the
#                           version.
#   out.credentials         the credentials Secret, for `out.mkEnv`: the
#                           one this package renders, the password
#                           dependency, or the one CloudNativePG writes.
#   out.tls                 whether PostgreSQL serves TLS (the postgres
#                           dependency's `out.tls`).
#
# root = the credentials Secret.
#
# Escape hatch: the instance's `partsOverlays`.
#
# Limits: Kix copies only a value it decrypts itself, so a password from any
# other source has to be delivered to both namespaces. The instance manager
# reads the role's Secret again when it changes, so a changed password there
# reaches the role without a new deploy.
#
# The role always owns the database. Removing the instance leaves the role
# and the database in PostgreSQL (the operator's reclaim policy `retain`).
# An extension must ship in the cluster's operand image or in an extension
# image the cluster mounts; the operator reports a missing one in the
# Database's status, and the deploy waits for it. The image decides the
# installed version. Kix checks a consumer's range only against a version
# that `extensionVersions` or the cnpg-cluster's `extensions` states, and
# the application checks its own at start.

{
  scope,
  lib,
  kix,
}:

let
  name = scope.instanceName;
  ns = scope.namespaceName;

  postgresDatabase = kix.contracts.postgresDatabase;

  # The extension versions the cluster states beside its extension images,
  # by name. A cnpg-pooler forwards its Cluster's.
  clusterVersions =
    deps:
    builtins.listToAttrs (
      map (e: lib.nameValuePair e.name e.version) (
        builtins.filter (e: builtins.isAttrs e && e ? version) (
          (deps.postgres or { }).out.extensions or [ ]
        )
      )
    );

  # The PostgreSQL identifiers stackgres-database admits, so an instance
  # moves between the two packages unchanged.
  identifier = lib.types.strMatching "[A-Za-z_][A-Za-z0-9_-]{0,62}";

  # Role names CloudNativePG reserves (DatabaseRoleSpec validations in
  # api/v1/databaserole_types.go upstream).
  reservedRole =
    user:
    builtins.elem user [
      "postgres"
      "streaming_replica"
    ]
    || lib.hasPrefix "pg_" user
    || lib.hasPrefix "cnpg_" user;
in
{
  meta = {
    description = "Logical database + role provisioned on a CloudNativePG cluster";
    owner = "platform";
    lifecycle = "stateful"; # other packages depend on this database existing
    scope = "namespace";
    defaultAliases = [ "database" ];
  };

  assertions =
    { config, deps, ... }:
    let
      requested = map (r: r.name) (postgresDatabase.helpers.requests config.extensions);
      unrequested = builtins.filter (n: !builtins.elem n requested) (
        builtins.attrNames config.extensionVersions
      );
      stated = builtins.filter (n: (clusterVersions deps) ? ${n}) (
        builtins.attrNames config.extensionVersions
      );
    in
    postgresDatabase.helpers.requestAssertions config.extensions (
      lib.mapAttrsToList (name: version: { inherit name version; }) (
        config.extensionVersions // clusterVersions deps
      )
    )
    ++ [
      {
        assertion = stated == [ ];
        option = "extensionVersions";
        message = "extensionVersions cannot set ${lib.concatStringsSep ", " stated} because extensions on cnpg-cluster already sets the version for this Database.";
        fix = "Remove ${lib.concatStringsSep ", " stated} from extensionVersions. To change the installed version, update image and provides in extensions on the cnpg-cluster instance.";
      }
      {
        assertion = unrequested == [ ];
        option = "extensionVersions";
        message = "extensionVersions includes extensions not requested in extensions or by any connected application: ${lib.concatStringsSep ", " unrequested}.";
        fix = "Remove ${lib.concatStringsSep ", " unrequested} from extensionVersions, or add the missing extension names to extensions.";
      }
      {
        # The Database CRD's validation rules on spec.name.
        assertion =
          !builtins.elem config.database [
            "postgres"
            "template0"
            "template1"
          ];
        message = "database \"${config.database}\" is reserved by PostgreSQL (postgres, template0, and template1), and CloudNativePG refuses a Database of that name. Set database to another name; it defaults to the instance name.";
      }
      {
        assertion = !reservedRole config.user;
        message = "user \"${config.user}\" is reserved by CloudNativePG (postgres, streaming_replica, and names starting with pg_ or cnpg_). Choose another role name.";
      }
    ];

  options = {
    database = lib.mkOption {
      type = identifier;
      default = name;
      defaultText = lib.literalMD "the instance name";
      description = "PostgreSQL database name to create: a letter or underscore, then up to 62 letters, digits, underscores, or hyphens. postgres, template0, and template1 are refused.";
    };

    user = lib.mkOption {
      type = identifier;
      default = name;
      defaultText = lib.literalMD "the instance name";
      description = "PostgreSQL role name to create, which owns the database: a letter or underscore, then up to 62 letters, digits, underscores, or hyphens. CloudNativePG's reserved names are refused.";
    };

    extensions = lib.mkOption {
      type = lib.types.listOf postgresDatabase.helpers.extensionRequest;
      default = [ ];
      description = ''
        PostgreSQL extensions to enable in this database (`spec.extensions` on
        the `Database`), each written as an extension name or `{ name;
        minVersion; belowVersion; source; }` specifying the accepted version
        range. Connected applications add their required extensions
        automatically. Each extension must be included in the cluster's
        PostgreSQL image or a mounted extension image. Set `extensionVersions`
        to pin or update the installed version.
      '';
    };

    extensionVersions = lib.mkOption {
      type = lib.types.attrsOf postgresDatabase.helpers.versionType;
      default = { };
      example = {
        vchord = "0.5.3";
      };
      description = ''
        Target version for each requested extension, keyed by extension name
        (sets `spec.extensions[].version` on the `Database`). Setting a version
        tells CloudNativePG to run `ALTER EXTENSION ... UPDATE TO` when the
        cluster image upgrades, and lets Kix check at build time that the
        version satisfies every connected application's required range
        (via `out.extensions`). When omitted for an extension, CloudNativePG
        installs the image's default version and leaves it unchanged across
        upgrades. For extensions configured in `extensions` on `cnpg-cluster`,
        set their versions in `provides` on `cnpg-cluster` instead. Listing them
        in `extensionVersions` stops the build.
      '';
    };

  };

  build =
    {
      self,
      config,
      postgres,
      cnpgOperator,
      password ? null,
      ...
    }:
    let
      dbName = config.database;
      userName = config.user;
      requests = postgresDatabase.helpers.requests config.extensions;
      versions = config.extensionVersions // clusterVersions { inherit postgres; };

      cluster =
        if postgres.out ? clusterName then
          postgres.out
        else
          scope.fail {
            message = "the postgres dependency publishes no out.clusterName, as with an import or a stackgres-cluster. This package creates a DatabaseRole and a Database for a cnpg-cluster.";
            fix = "Wire one, or a cnpg-pooler in front of one, with deps.postgres = ref.<namespace>.<instance>.";
          };
      crds =
        if cnpgOperator.out ? crds then
          cnpgOperator.out.crds
        else
          scope.fail {
            message = "the cnpgOperator dependency publishes no out.crds, as with an import.";
            fix = "Wire a managed cnpg-operator instance with deps.cnpgOperator = ref.<namespace>.<instance>.";
          };

      passwordAdvice = "Give the password as the dependency `password`: a packages.secret instance in this namespace with source set to a SOPS file that holds `password`, and keys = [ \"password\" ], wired with deps.password = ref.<namespace>.<instance>. A secret that Kix does not fill from a SOPS file, such as a secret-ref or an external-secret, must also hold `username`, equal to the database's user, and list it in keys.";

      # Without a password dependency, CloudNativePG makes the password and
      # writes the Secret, in the cluster's namespace.
      generated = password == null;

      # Whether the role is the owner of the database that the cluster
      # creates at bootstrap. The operator keeps that role's password equal
      # to its own Secret, so a DatabaseRole must not set another.
      application = postgres.out.application or null;
      isApplicationOwner = generated && application != null && application.owner == userName;

      # With a SOPS file Kix decrypts the password itself, so it renders the
      # Secrets in both namespaces. Otherwise the site delivers both.
      sops = if generated then null else passwordDep.out.sops or null;
      fromSops = sops != null;
      passwordDep =
        let
          dep = kix.contracts.secret.helpers.use {
            inherit scope;
            arg = "password";
            dep = password;
            keys = [ "password" ];
          };
          declared = dep.out.keys or [ ];
        in
        (
          if generated then
            if backendScope.namespaceName == ns then
              null
            else
              scope.fail {
                dependency = "password";
                message = "This database has no `password` dependency, and its cluster runs in another namespace, ${backendScope.namespaceName}. CloudNativePG would write a generated password there, where applications in ${ns} cannot read it.";
                fix = "Move this instance and its applications to ${backendScope.namespaceName}, or set deps.password. ${passwordAdvice}";
              }
          else if dep.out ? sops || builtins.elem "username" declared then
            dep
          else
            scope.fail {
              message = "deps.password resolved to secret \"${dep.out.name}\", which Kix does not fill from a SOPS file, so it is also the credentials Secret the app reads.";
              fix = "Add `username` (equal to user, \"${userName}\") to that secret and to its keys, or use a packages.secret with a SOPS source.";
            }
        );

      # The cluster's namespace, for the role, the database, and the
      # password Secret the role reads.
      backendScope = scope.forService postgres;

      # Unique in the cluster's namespace across consumer namespaces.
      backendName = "${ns}-${name}";
      generatedSecret = "${backendName}-password";

      labels = {
        "app.kubernetes.io/name" = "cnpg-database";
        "app.kubernetes.io/instance" = name;
        ${kix.keys.dbCluster} = cluster.clusterName;
      };

      secretMeta = {
        classification = "credential";
        rotationPolicy = "manual";
      };

      # In the consumer's namespace. From a SOPS file, the deploy fills
      # `password`. Otherwise the password dependency is the credentials.
      credentials =
        if generated then
          scope.mkSecretRef {
            name = if isApplicationOwner then application.secretName else generatedSecret;
            type = "kubernetes.io/basic-auth";
            keys = [
              "username"
              "password"
            ];
            requires = [ postgres ] ++ lib.optional (!isApplicationOwner) self.role;
          }
        else if fromSops then
          scope.mkSecret {
            name = "${name}-credentials";
            keys = [
              "username"
              "password"
              "database"
              "host"
              "port"
            ];
            stringData = {
              username = userName;
              database = dbName;
              host = cluster.fqdn;
              port = cluster.port;
            };
            inherit (sops) source;
            inherit labels;
            meta = secretMeta;
          }
        else
          scope.mkSecretRef {
            name = passwordDep.out.name;
            keys = [
              "username"
              "password"
            ];
          };

      # CloudNativePG reads a role's password from a basic-auth Secret
      # whose `username` is the role name: rendered from the same SOPS file
      # as `credentials`, or written there by the site.
      rolePassword =
        if generated then
          null
        else if fromSops then
          backendScope.mkSecret {
            name = "${backendName}-role";
            type = "kubernetes.io/basic-auth";
            keys = [
              "username"
              "password"
            ];
            stringData = {
              username = userName;
            };
            inherit (sops) source;
            inherit labels;
            meta = secretMeta;
          }
        else
          backendScope.mkSecretRef {
            name = "${backendName}-role";
            type = "kubernetes.io/basic-auth";
            keys = [
              "username"
              "password"
            ];
          };

      role =
        if isApplicationOwner then
          null
        else
          backendScope.mkCR crds.DatabaseRole {
            name = backendName;
            inherit labels;
            spec = {
              cluster.name = cluster.clusterName;
              name = userName;
              login = true;
            }
            // (
              if generated then
                {
                  password = {
                    mode = "generate";
                    secret = generatedSecret;
                  };
                }
              else
                { passwordSecret.name = self.rolePassword.out.name; }
            );
          };

      database = backendScope.mkCR crds.Database {
        name = backendName;
        inherit labels;
        # The owner must exist before the instance manager creates the
        # database.
        requires = lib.optional (self.role != null) self.role;
        spec = {
          cluster.name = cluster.clusterName;
          name = dbName;
          owner = userName;
        }
        // lib.optionalAttrs (requests != [ ]) {
          extensions = map (
            r:
            {
              inherit (r) name;
              ensure = "present";
            }
            // lib.optionalAttrs (versions ? ${r.name}) {
              version = versions.${r.name};
            }
          ) requests;
        };
      };
    in
    builtins.seq passwordDep {
      inherit
        credentials
        rolePassword
        role
        database
        ;

      # The postgres dependency's out with the Database added to each
      # value, and its Service reference as a part, so a consumer of
      # out.host waits for the Database and gets egress to PostgreSQL
      # (scope.forwardEdges).
      pg = scope.forwardEdges postgres [ self.database ];

      # region:postgresDatabaseCheck
      root = {
        resource = credentials;
        # `requires` puts the Database, and the role and Secret it
        # requires, in this instance's own closure even when no consumer
        # reads `out.host`. `credentials` does not reference them and can be
        # applied first.
        requires = [ self.database ];

        out = kix.contracts.postgresDatabase.check scope {
          host = self.pg.fqdn;
          port = self.pg.port;
          database = dbName;
          username = userName;
          extensions = map (
            r:
            if versions ? ${r.name} then
              {
                inherit (r) name;
                version = versions.${r.name};
              }
            else
              r.name
          ) requests;
          inherit credentials;
          tls = postgres.out.tls or null;
        };
      };
      # endregion:postgresDatabaseCheck
    };
}
