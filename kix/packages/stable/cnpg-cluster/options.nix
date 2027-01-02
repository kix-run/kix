# Options of the cnpg-cluster package. Kept free of `scope` so
# `docs/nix/reference.nix` can evaluate options statically.
{
  lib,
  kix,
  availability,
  credentialSelectors,
}:
{
  instances = lib.mkOption {
    type = lib.types.ints.positive;
    default = kix.availability.pick availability {
      none = 1;
      pod = 2;
      node = 2;
      zone = 2;
    };
    defaultText = lib.literalExpression "kix.availability.pick availability { none = 1; pod = 2; node = 2; zone = 2; }";
    description = "PostgreSQL instances (`spec.instances`): one primary, the rest streaming replicas the operator fails over to.";
  };

  image = kix.options.image {
    repository = "ghcr.io/cloudnative-pg/postgresql";
    tag = "18.7-standard-trixie";
    digest = "sha256:2c01920338218c98ca3187ab7a7af35e2398dce8cfda934c37defffbb602843c";
    description = "PostgreSQL operand image (`spec.imageName`). The tag must start with the PostgreSQL version. The `standard` images include contrib extensions, `pgvector`, `pgaudit`, and `pg_failover_slots`.";
  };

  resources = kix.options.resources {
    requests = {
      cpu = "1";
      memory = "2Gi";
    };
    limits = {
      cpu = "1";
      memory = "2Gi";
    };
  };

  storage = {
    size = lib.mkOption {
      type = kix.types.quantity;
      default = "20Gi";
      description = "Size of each instance's data volume (`spec.storage.size`).";
    };
    storageClass = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = null;
      description = "StorageClass of the data volumes. Null takes the `storageClasses` dependency's class, or the cluster's default class without one.";
    };
  };

  metrics = kix.options.monitor // {
    maxReplicationLag = lib.mkOption {
      type = kix.types.promDuration;
      default = "5m";
      example = "30s";
      description = "Maximum replay lag before `CNPGReplicationLagHigh` fires, as a Prometheus duration.";
    };
    maxArchiveAge = lib.mkOption {
      type = kix.types.promDuration;
      default = "15m";
      example = "5m";
      description = "How long finished WAL segments may wait with none archived before `CNPGWALArchivingStalled` fires, as a Prometheus duration.";
    };
    maxBackupAge = lib.mkOption {
      type = lib.types.nullOr kix.types.promDuration;
      default = null;
      example = "15d";
      description = "Maximum age of the last completed base backup before `CNPGBackupMissing` fires, as a Prometheus duration. Null derives it from `backup.schedule` via `kix.schedules.staleAfter` (two periods plus two hours). Must be set explicitly when `backup.schedule` has no derivable period.";
    };
  };

  backup = lib.mkOption {
    type = lib.types.nullOr (
      lib.types.submodule {
        options = {
          destinationPath = lib.mkOption {
            type = lib.types.strMatching "s3://[^/]+(/.*)?";
            example = "s3://pg-backups/main";
            description = "Where WAL and base backups go, as `s3://<bucket>[/<prefix>]` (`configuration.destinationPath`). The plugin writes under `serverName`.";
          };
          serverName = lib.mkOption {
            type = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9][-A-Za-z0-9._]*");
            default = null;
            example = "pg";
            description = ''
              Folder under `destinationPath` that this Cluster archives to
              (the plugin's `serverName` parameter). Null uses
              `<namespace>-<instance>`.
            '';
          };
          schedule = lib.mkOption {
            type = lib.types.nonEmptyStr;
            default = "0 0 0 * * *";
            description = "When to take a base backup (`spec.schedule` on ScheduledBackup): six cron fields with seconds first, or `@yearly`, `@annually`, `@monthly`, `@weekly`, `@daily`, `@midnight`, `@hourly`, or `@every <duration>`.";
          };
          endpointScheme = lib.mkOption {
            type = lib.types.nullOr (
              lib.types.enum [
                "http"
                "https"
              ]
            );
            default = null;
            description = "Scheme of the `endpointService` dependency's URL in `configuration.endpointURL` (null means `http`). Set only with an `endpointService` dependency.";
          };
          retention = lib.mkOption {
            type = lib.types.nullOr (lib.types.strMatching "[1-9][0-9]*[dwm]");
            default = null;
            example = "30d";
            description = "Retention window (`retentionPolicy` on ObjectStore): a number followed by `d`, `w`, or `m`. Null keeps everything.";
          };
          credentialKeys =
            lib.genAttrs credentialSelectors (
              s:
              lib.mkOption {
                type = lib.types.nullOr lib.types.nonEmptyStr;
                default = null;
                description = "Key in the `storageCredentials` Secret that holds `${s}`. Defaults to `${s}` when `null`. Cannot be set when `storageCredentials` is a cloud identity.";
              }
            )
            // {
              region = lib.mkOption {
                type = lib.types.nullOr lib.types.nonEmptyStr;
                default = null;
                description = "Key in the `storageCredentials` Secret that holds the S3 region. When `null`, no region key is read from the Secret. Cannot be set when `storageCredentials` is a cloud identity.";
              };
            };
          extraSpec = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
            example = {
              configuration = {
                endpointURL = "https://s3.example.com";
                wal.compression = "zstd";
              };
            };
            description = ''
              Merged over the `ObjectStore` spec. Refused:
              `configuration.destinationPath`, `configuration.s3Credentials`,
              `retentionPolicy`, and, with an `endpointService` dependency,
              `configuration.endpointURL`. An `endpointURL` pointing to an
              in-cluster `.svc` hostname is refused; wire `endpointService`
              instead.
            '';
          };
        };
      }
    );
    default = null;
    description = ''
      WAL archiving and scheduled base backups to S3 through the Barman Cloud
      plugin, both compressed with lz4 (`extraSpec` can choose another method). Requires the `barmanCloud` and `storageCredentials` dependencies
      when set. Pass a Secret instance with S3 access keys or an AWS IAM role
      (`kix.cloudIdentity.aws { roleArn = "..."; }`) as `storageCredentials`.
    '';
  };

  restore = lib.mkOption {
    type = lib.types.nullOr (
      lib.types.submodule {
        options = {
          serverName = lib.mkOption {
            type = lib.types.strMatching "[A-Za-z0-9][-A-Za-z0-9._]*";
            example = "data-postgres";
            description = ''
              Folder under `backup.destinationPath` that holds the backups to
              restore: the `backup.serverName` of the Cluster that wrote
              them, `<namespace>-<instance>` by default. It must differ
              from this Cluster's own `backup.serverName`, because
              CloudNativePG archives only into an empty folder.
            '';
          };
          targetTime = lib.mkOption {
            type = lib.types.nullOr lib.types.nonEmptyStr;
            default = null;
            example = "2026-12-23T10:00:00Z";
            description = ''
              Point in time to restore to (`recoveryTarget.targetTime`), as
              an RFC 3339 timestamp with its time zone. CloudNativePG
              starts from the last base backup before it and replays the
              archived WAL up to it. Null replays all archived WAL.
            '';
          };
        };
      }
    );
    default = null;
    description = ''
      Create the Cluster from the backups in the `backup` store
      (`bootstrap.recovery` through the Barman Cloud plugin), instead of an
      empty database. CloudNativePG restores only when it creates the
      Cluster, so to restore over a Cluster that exists, delete the Cluster
      and deploy again. Each restore needs a new, empty
      `backup.serverName`. Once the Cluster runs, setting `restore` back to
      null keeps its data. Requires `backup`, and cannot be combined with
      `import`.
    '';
  };

  import = lib.mkOption {
    type = lib.types.nullOr (
      lib.types.submodule {
        options = {
          type = lib.mkOption {
            type = lib.types.enum [
              "microservice"
              "monolith"
            ];
            default = "microservice";
            description = ''
              `microservice` copies one database into the application
              database (`bootstrap.initdb.database`, owned by
              `bootstrap.initdb.owner`) and no roles. `monolith` copies the
              listed databases and roles and keeps their owners.
            '';
          };
          databases = lib.mkOption {
            type = lib.types.nonEmptyListOf lib.types.nonEmptyStr;
            example = [ "registry" ];
            description = "Databases to copy from the source. `microservice` takes exactly one; `monolith` also takes `*` for every database.";
          };
          roles = lib.mkOption {
            type = lib.types.listOf lib.types.nonEmptyStr;
            default = [ ];
            description = "Roles to copy, with `monolith` only. `*` copies every role.";
          };
          user = lib.mkOption {
            type = lib.types.nonEmptyStr;
            example = "postgres";
            description = "Role the import connects as. It must be able to read every object in the databases, and with `monolith`, the roles.";
          };
          sourceDatabase = lib.mkOption {
            type = lib.types.nonEmptyStr;
            default = "postgres";
            description = "Database the import first connects to on the source (`connectionParameters.dbname`).";
          };
          sslMode = lib.mkOption {
            type = lib.types.enum [
              "disable"
              "allow"
              "prefer"
              "require"
              "verify-ca"
              "verify-full"
            ];
            default = "verify-full";
            description = ''
              libpq `sslmode` for the connection to the source. `verify-ca`
              and `verify-full` check the source's certificate against the
              `importCa` dependency, so they need one. `require` encrypts
              the connection without checking whose certificate it is.
            '';
          };
          passwordKey = lib.mkOption {
            type = lib.types.nonEmptyStr;
            default = "password";
            description = "Key of the `importPassword` Secret that holds the password of `user`.";
          };
          extraSpec = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
            example = {
              pgDumpExtraOptions = [ "--jobs=2" ];
              postImportApplicationSQL = [ "ANALYZE" ];
            };
            description = "Merged over `bootstrap.initdb.import`. Refused: `type`, `databases`, `roles`, and `source`. CloudNativePG runs `postImportApplicationSQL` after a microservice import only, so it is refused on a monolith import.";
          };
        };
      }
    );
    default = null;
    description = ''
      Copy databases from another PostgreSQL server when the Cluster is
      created (`bootstrap.initdb.import`). CloudNativePG runs `pg_dump`
      against the source and `pg_restore` into the new primary, once,
      before the instance starts. Writes to the source after that are not
      copied, so stop them before the first deploy. The source can run an
      older major version. Requires the `importSource` and `importPassword`
      dependencies when non-null.
    '';
  };

  extensions = lib.mkOption {
    type = lib.types.listOf (
      lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.strMatching "[a-z0-9]([-a-z0-9_]*[a-z0-9])?";
            description = "Unique name for the image volume, mounted at `/extensions/<name>`: up to 59 lowercase letters, digits, hyphens, or underscores, starting and ending with a letter or digit. Set the PostgreSQL extension names in `provides`.";
          };
          image = kix.options.image {
            description = "Container image containing the extension files or shared libraries (such as `ghcr.io/cloudnative-pg/pgvector`), mounted read-only into each PostgreSQL pod. Set `repository` and `tag`, plus `digest` to pin the image.";
          };
          provides = lib.mkOption {
            type = lib.types.attrsOf kix.contracts.postgresDatabase.helpers.versionType;
            example = {
              vector = "0.8.1";
            };
            description = "PostgreSQL extensions in the image, mapping each `CREATE EXTENSION` name to its version (dot-separated numbers such as `\"0.8.1\"`). When a connected `cnpg-database` enables one of these extensions, CloudNativePG installs that version. At build time, Kix checks each version against the ranges required on the database and by connected applications. Set `{ }` when the image supplies only shared libraries.";
          };
          extension_control_path = lib.mkOption {
            type = lib.types.nullOr (lib.types.listOf lib.types.str);
            default = null;
            description = "Directories in the image (relative to the image root, without `..`) to add to PostgreSQL's `extension_control_path`, where PostgreSQL looks for `.control` and SQL files. Leave `null` for CloudNativePG's default (`\"/share\"`).";
          };
          dynamic_library_path = lib.mkOption {
            type = lib.types.nullOr (lib.types.listOf lib.types.str);
            default = null;
            description = "Directories in the image (relative to the image root, without `..`) to add to PostgreSQL's `dynamic_library_path`, where PostgreSQL loads extension `.so` modules. Leave `null` for CloudNativePG's default (`\"/lib\"`).";
          };
          ld_library_path = lib.mkOption {
            type = lib.types.nullOr (lib.types.listOf lib.types.str);
            default = null;
            description = "Directories in the image (relative to the image root, without `..`) to add to `LD_LIBRARY_PATH` on the PostgreSQL process, for extra shared libraries that an extension links against. Leave `null` for CloudNativePG's default.";
          };
          bin_path = lib.mkOption {
            type = lib.types.nullOr (lib.types.listOf lib.types.str);
            default = null;
            description = "Directories in the image (relative to the image root, without `..`) to append to `PATH` on the PostgreSQL process. Leave `null` for CloudNativePG's default.";
          };
          env = lib.mkOption {
            type = lib.types.listOf (
              lib.types.submodule {
                options = {
                  name = lib.mkOption {
                    type = lib.types.strMatching "[a-zA-Z_][a-zA-Z0-9_]*";
                    description = "Name of the environment variable.";
                  };
                  value = lib.mkOption {
                    type = lib.types.str;
                    description = "Value of the environment variable. CloudNativePG replaces `\${image_root}` with the image's mount path (`/extensions/<name>`). In `.nix` files, escape `\${` as `\"\\\${image_root}/share\"`.";
                  };
                };
              }
            );
            default = [ ];
            description = "Environment variables to set in the PostgreSQL process for this image. Changing `env` does not trigger a pod restart, so changes take effect only after the PostgreSQL pods restart.";
          };
        };
      }
    );
    default = [ ];
    example = lib.literalExpression ''
      [
        {
          name = "pgvector";
          image = {
            repository = "ghcr.io/cloudnative-pg/pgvector";
            tag = "0.8.1-18-trixie";
            digest = "sha256:...";
          };
          provides.vector = "0.8.1";
        }
      ]
    '';
    description = ''
      PostgreSQL extensions to mount from separate container images
      (`spec.postgresql.extensions`). CloudNativePG mounts each image read-only
      into the PostgreSQL pods. Each entry's `provides` maps the extensions in
      that image to their versions (one image can supply several extensions, or
      only shared libraries). When a connected `cnpg-database` (directly or
      through `cnpg-pooler`) enables a listed extension, CloudNativePG installs
      the version from `provides`. At build time, Kix checks that version
      against the version ranges requested on the database and by connected
      applications.

      To upgrade an extension, update the entry's `image` and its version in `provides` together.
      CloudNativePG restarts the PostgreSQL pods to mount the new image and
      updates the extension in each database. Right after the `Cluster` changes,
      it still reports `Ready` before the pods begin restarting, so the first
      `kix deploy` can time out waiting for the `Database`. CloudNativePG
      finishes the upgrade in the background, so run `kix deploy` again once the
      pods have restarted.

      Requires PostgreSQL 18 or newer, containerd 2.1 or newer (or CRI-O 1.31 or
      newer) on each node, and Kubernetes image volumes. Image volumes are
      enabled by default in Kubernetes 1.35 and newer, and require the
      `ImageVolume` feature gate on the API server and kubelets in Kubernetes
      1.33 and 1.34. Kix stops the build if `image.tag` is older than PostgreSQL
      18 or `k8sVersion` is older than 1.33, and emits warning
      `package.cnpg-cluster.imageVolumeFeatureGate` when `k8sVersion` is 1.33 or
      1.34. Kix cannot check cluster feature gates or the node container
      runtime.
    '';
  };

  walKeepSize = lib.mkOption {
    type = lib.types.nullOr kix.types.quantity;
    default = null;
    example = "2Gi";
    description = "WAL that each instance keeps for a standby (PostgreSQL's `wal_keep_size`). After a failover, a standby that is behind needs the WAL that the lost primary had not archived yet, and gets it from the new primary if that still has it. `null` derives it, with two or more `instances` and a `backup`: a tenth of the volume that holds the WAL, at least `512Mi` and at most `4Gi`. Otherwise the operator's default of `512MB` stays. Changing it restarts nothing. CloudNativePG refuses it together with a new PostgreSQL image (`Can't change image name and configuration at the same time`): set `512Mi` for the deploy that brings the image, and remove it for the next one.";
  };

  extraSpec = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = {
      postgresql.parameters.max_connections = "200";
    };
    description = ''
      Merged over the `Cluster` spec. Refused: `instances`, `imageName`,
      `imageCatalogRef`, `resources`, `storage.size`, `storage.storageClass`,
      `affinity.enablePodAntiAffinity`, `monitoring.enablePodMonitor`,
      `bootstrap.initdb.import` (set `import` instead), when `backup` is
      set, `plugins` and `backup.barmanObjectStore`, when `import` is
      set, `externalClusters`, `bootstrap.recovery`, and
      `bootstrap.pg_basebackup`, and, with a `superuserPassword`
      dependency, `enableSuperuserAccess` and `superuserSecret`.
      `topologySpreadConstraints` replaces the spread derived from the
      availability level, and at `node` and `zone` must still keep the
      instances on separate nodes or zones (`[K3077]`). `enablePDB`,
      `smartShutdownTimeout` (`0`), and `primaryUpdateMethod` (`switchover`
      with two or more `instances`) replace the package defaults.
    '';
  };
}
