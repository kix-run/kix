# Options of the percona-mongodb-cluster package. Kept free of `scope` so
# `docs/nix/reference.nix` can evaluate options statically.
{
  lib,
  kix,
  availability,
}:
{
  replicas = lib.mkOption {
    type = lib.types.enum [
      1
      3
      5
      7
    ];
    # One member cannot survive its own pod's restart, and electing a primary
    # needs a majority, so every level above `none` takes three.
    default = kix.availability.pick availability {
      none = 1;
      pod = 3;
      node = 3;
      zone = 3;
    };
    defaultText = lib.literalExpression "kix.availability.pick availability { none = 1; pod = 3; node = 3; zone = 3; }";
    description = "Members of the replica set (`spec.replsets[0].size`): one primary, the rest secondaries that can take over. An odd number, at most 7, because MongoDB allows seven voting members.";
  };

  image = kix.options.image {
    repository = "docker.io/percona/percona-server-mongodb";
    tag = "8.0.38-16";
    digest = "sha256:60ec65283ad2108622762910fc964ed4a2617efd05301c691dcb203a04566d97";
    description = "Percona Server for MongoDB image (`spec.image`). The tag must start with the MongoDB version. MongoDB upgrades one major version at a time (7.0 to 8.0).";
  };

  caCertificate = lib.mkOption {
    type = lib.types.str;
    example = lib.literalExpression "builtins.readFile ./mongodb-ca.crt";
    description = "PEM text of the CA certificate in the `certificateAuthority` Secret. Clients check the members' certificates against it, and it may hold more than one certificate. It is public, so it can be in Git as it is. Leave the private key out.";
  };

  settings = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = {
      operationProfiling = {
        mode = "slowOp";
        slowOpThresholdMs = 200;
      };
    };
    description = "mongod.conf as an attribute set (`spec.replsets[0].configuration`), with MongoDB's own names. A change restarts the members one at a time. Refused, because the package or the operator sets them: `net.port`, `net.tls.mode`, `net.tls.allowConnectionsWithoutCertificates`, `net.tls.certificateKeyFile`, `net.tls.CAFile`, `net.tls.clusterFile`, `net.tls.clusterCAFile`, `net.ssl`, `replication.replSetName`, `security.authorization`, `security.clusterAuthMode`, `security.keyFile`, `security.enableEncryption`, `security.encryptionKeyFile`, `security.vault`, `security.kmip`, `security.transitionToAuth`, and names with a dot, such as `\"net.port\"`.";
  };

  # The mongod container. The operator sizes the WiredTiger cache from the
  # memory limit: half of what is left after 1 GiB.
  resources = kix.options.resources {
    requests = {
      cpu = "500m";
      memory = "2Gi";
    };
    limits = {
      cpu = "2";
      memory = "2Gi";
    };
  };

  storage = {
    size = lib.mkOption {
      type = kix.types.quantity;
      default = "20Gi";
      description = "Size of each member's data volume. A larger size grows the volumes when the StorageClass allows expansion. A smaller size does not shrink them, because the package leaves the operator's volume shrinking off.";
    };
    storageClass = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = null;
      description = "StorageClass of the data volumes. Null takes the `storageClasses` dependency's class, or the cluster's default class without one.";
    };
  };

  metrics = kix.options.monitor // {
    image = kix.options.image {
      repository = "docker.io/percona/mongodb_exporter";
      tag = "0.56.0";
      digest = "sha256:2c74ea4e64550c152146f5c8abee2abe911ad4321b65a921e423c6716371675a";
      description = "Image of the metrics exporter.";
    };
    resources = kix.options.resources {
      requests = {
        cpu = "50m";
        memory = "64Mi";
      };
      limits = {
        cpu = "500m";
        memory = "256Mi";
      };
    };
    maxReplicationLag = lib.mkOption {
      type = kix.types.promDuration;
      default = "1m";
      example = "5m";
      description = "Maximum time a secondary may be behind the primary before `MongoDBReplicationLagHigh` fires, as a Prometheus duration.";
    };
    maxBackupAge = lib.mkOption {
      type = lib.types.nullOr kix.types.promDuration;
      default = null;
      example = "15d";
      description = "Maximum age of the last completed backup before `MongoDBBackupMissing` fires, as a Prometheus duration. Null derives it from `backup.schedule` with `kix.schedules.staleAfter` (two periods plus two hours). Must be set when `backup.schedule` has no derivable period.";
    };
  };

  # Outside `backup` because the PerconaServerMongoDB schema requires the
  # image even while backups are off.
  backupImage = kix.options.image {
    repository = "docker.io/percona/percona-backup-mongodb";
    tag = "2.17.1";
    digest = "sha256:4ca3b7d67106a2a90cef6b697d8da6b7154c0fdebd2641b2ec57e6db5e0450d9";
    description = "Percona Backup for MongoDB image (`spec.backup.image`), which runs beside each member while `backup` is set.";
  };

  backup = lib.mkOption {
    type = lib.types.nullOr (
      lib.types.submodule {
        options = {
          destinationPath = lib.mkOption {
            type = lib.types.strMatching "s3://[^/]+(/.*)?";
            example = "s3://mongodb-backups/chat";
            description = "Where backups go, as `s3://<bucket>[/<prefix>]`. Each replica set writes to a `folder` of its own under it. Kubernetes clusters that share a bucket need a prefix each.";
          };
          folder = lib.mkOption {
            type = lib.types.nullOr (lib.types.strMatching "[^/]+(/[^/]+)*");
            default = null;
            example = "data/old-name";
            description = "Folder under `destinationPath` for the backups of this replica set. Null uses `<namespace>/<instance>`. Set it to go on with the backups of an instance that had another name. Never give two replica sets the same folder: a restore can then use the wrong oplog, and each deletes the other's.";
          };
          region = lib.mkOption {
            type = lib.types.nonEmptyStr;
            default = "us-east-1";
            description = "S3 region of the bucket.";
          };
          endpointUrl = lib.mkOption {
            type = lib.types.nullOr (lib.types.strMatching "https?://[^/?#]+");
            default = null;
            example = "https://s3.example.com";
            description = "URL of an S3-compatible store outside the cluster. Null means Amazon S3, or the `endpointService` dependency when one is wired.";
          };
          endpointScheme = lib.mkOption {
            type = lib.types.nullOr (
              lib.types.enum [
                "http"
                "https"
              ]
            );
            default = null;
            description = "Scheme for the `endpointService` dependency. Null means the scheme of the URL that instance publishes, or `http` when it publishes only a Service. Set only with an `endpointService` dependency.";
          };
          schedule = lib.mkOption {
            type = lib.types.nonEmptyStr;
            default = "0 0 * * *";
            description = "When to take a backup, in UTC: five cron fields, or `@yearly`, `@annually`, `@monthly`, `@weekly`, `@daily`, `@midnight`, or `@hourly`.";
          };
          type = lib.mkOption {
            type = lib.types.enum [
              "logical"
              "physical"
            ];
            default = "logical";
            description = "`logical` dumps the documents, and a restore works while the replica set runs. `physical` copies the data files, which is faster for large databases, and a restore restarts every member. A new type starts a new series of scheduled backups, and `keep` no longer deletes those of the old type.";
          };
          pointInTimeRecovery = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Upload the oplog every ten minutes between backups, so a restore can pick a moment after the oldest backup completed (`spec.backup.pitr.enabled`). The time between a restore and the next completed backup is not covered.";
          };
          keep = lib.mkOption {
            type = lib.types.nullOr lib.types.ints.positive;
            default = null;
            example = 14;
            description = "Number of scheduled backups to keep. The operator deletes older ones, and their files in the store. Deleting a scheduled `PerconaServerMongoDBBackup` or its namespace then deletes the files too. Null keeps every backup, and its files stay when the object is deleted. A change from or to null starts a new series of backups, and `keep` does not delete those of the old series.";
          };
          resources = kix.options.resources {
            requests = {
              cpu = "50m";
              memory = "128Mi";
            };
            limits = {
              cpu = "1";
              memory = "1Gi";
            };
          };
          configuration = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
            example = {
              backupOptions.numParallelCollections = 4;
            };
            description = "Merged over the options of Percona Backup for MongoDB (`spec.backup.configuration`). The package sets `backupOptions.numParallelCollections` and `restoreOptions.numParallelCollections` to 1, and `restoreOptions.maxDownloadBufferMb` to 256. More collections at a time need higher `resources.limits`.";
          };
          extraStorage = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
            example = {
              serverSideEncryption.sseAlgorithm = "AES256";
            };
            description = "Merged over the store's settings: `spec.backup.storages.main.s3` for Amazon S3, and `spec.backup.storages.main.minio` for another store. Refused: `bucket`, `prefix`, `region`, `endpointUrl`, `secure`, and `credentialsSecret`.";
          };
        };
      }
    );
    default = null;
    description = "Scheduled backups to an S3 store with Percona Backup for MongoDB. Requires the `storageCredentials` dependency.";
  };

  extraReplset = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = {
      podDisruptionBudget.maxUnavailable = 0;
    };
    description = "Merged over the replica set (`spec.replsets[0]`). Refused: `name`, `size`, `resources`, `volumeSpec`, `storage.engine`, `serviceAccountName`, `expose`, `arbiter`, `nonvoting`, `hidden`, and `configuration` (use `settings`). `env` is added to the mongod container's variables and may not set `HOME`. `topologySpreadConstraints` and `affinity` replace the placement derived from the availability level, and at `node` and `zone` must still keep the members on separate nodes or zones (`[K3077]`).";
  };

  extraSpec = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = {
      updateStrategy = "RollingUpdate";
    };
    description = "Merged over the `PerconaServerMongoDB` spec. Refused: `crVersion`, `image`, `initImage`, `replsets` (use `extraReplset`), `backup`, `sharding`, `search`, `secrets.users`, `secrets.encryptionKey`, `secrets.keyFile`, `secrets.ssl`, `secrets.sslInternal`, `secrets.sslPBM`, `allowUnsafeConfigurations`, `tls.certManagementPolicy`, `tls.issuerConf` with a `certManager` dependency, `clusterServiceDNSSuffix`, `clusterServiceDNSMode`, `unmanaged`, `upgradeOptions.apply`, `unsafeFlags.replsetSize`, and `pause`. `tls.mode` is `requireTLS`, and may be `preferTLS` for an application that cannot use TLS.";
  };
}
