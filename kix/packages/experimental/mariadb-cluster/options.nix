# Options of the mariadb-cluster package. Kept free of `scope` so
# `docs/nix/reference.nix` can evaluate options statically.
{
  lib,
  kix,
  availability,
}:
let
  # A path below the bucket. The operator joins it to a file name, so it
  # carries no slash at either end.
  prefixType = lib.types.strMatching "[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*";
in
{
  replicas = lib.mkOption {
    type = lib.types.ints.between 1 9;
    # With two servers, a restart of the only replica leaves the primary
    # without one to acknowledge its writes. Three keep one through every
    # rolling update.
    default = kix.availability.pick availability {
      none = 1;
      pod = 3;
      node = 3;
      zone = 3;
    };
    defaultText = lib.literalExpression "kix.availability.pick availability { none = 1; pod = 3; node = 3; zone = 3; }";
    description = "MariaDB servers (`spec.replicas`). With more than one, one server is the primary, which takes the writes, and the others are replicas that can take over. An instance cannot change between one server and several: see the package header for how to move the data.";
  };

  image = kix.options.image {
    repository = "docker.io/library/mariadb";
    tag = "12.3.4";
    digest = "sha256:b34e1f2b9d369e43e98f3345357ad009bbbe05ccba97c83f1ee616b6f614d021";
    description = "MariaDB image (`spec.image`). The tag must start with the MariaDB version, and mariadb-operator must support its major.minor version. 12.3 is a long-term support release, maintained until June 2029. MariaDB cannot go back to an older major.minor version on the same data.";
  };

  resources = kix.options.resources {
    requests = {
      cpu = "500m";
      memory = "2Gi";
    };
    limits = {
      cpu = "2";
      memory = "2Gi";
    };
    description = "Resource requests and limits for each MariaDB server. The package gives InnoDB half of `limits.memory` as its buffer pool. Each field keeps its default until set, and null removes a default.";
  };

  settings = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.oneOf [
        lib.types.bool
        lib.types.int
        lib.types.str
      ]
    );
    default = { };
    example = {
      max_connections = 300;
      slow_query_log = true;
      long_query_time = "0.5";
    };
    description = "MariaDB server variables, written to the `[mariadb]` section of my.cnf. A change restarts the servers one at a time. The package sets `innodb_buffer_pool_size` to half of the memory limit, with more than one server `slave_net_timeout` to 120 seconds, and with more than one server or an `s3Bucket` also `binlog_expire_logs_seconds` to 604800 (7 days) and `max_binlog_size` to 268435456 (256 MiB). A value here replaces any of them. Variables that the operator sets, such as `read_only`, `server_id`, and `ssl_ca`, are refused.";
  };

  storage = {
    size = lib.mkOption {
      type = kix.types.quantity;
      default = "20Gi";
      description = "Size of each server's data volume, which also holds its binary logs. A larger size grows the volumes when the StorageClass allows expansion. The operator refuses a smaller size.";
    };
    storageClass = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = null;
      description = "StorageClass of the data volumes. Null takes the `storageClasses` dependency's class, or the cluster's default class without one. It cannot change after the first deploy.";
    };
  };

  tls.required = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Refuse every client that connects without TLS (`spec.tls.required`). The servers always offer TLS 1.3, and replication always uses it. Many applications connect without TLS unless they are configured for it, so check each one before you turn this on.";
  };

  replication = {
    acknowledgementTimeout = lib.mkOption {
      type = kix.types.promDuration;
      default = "10s";
      example = "1h";
      description = "How long a commit waits for a replica to confirm that it has the transaction (`rpl_semi_sync_master_timeout`). After that the primary commits without a confirmation until a replica catches up, and a failover in that time can lose those transactions. With a longer time, writes stop for longer when no replica answers.";
    };
    maxLag = lib.mkOption {
      type = kix.types.promDuration;
      default = "30s";
      example = "2m";
      description = "How far a replica may be behind the primary and still count as ready (`replica.maxLagSeconds`). The operator does not promote a replica that is further behind, and it waits for that replica before a rolling update.";
    };
    recoverReplicas = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "When a replica cannot continue replication, delete its data and fill it again from a new backup of a healthy server (`replica.recovery`). Needs the `s3Bucket` dependency. Has no effect with one server.";
    };
  };

  backup = {
    prefix = lib.mkOption {
      type = lib.types.nullOr prefixType;
      default = null;
      example = "shop/mariadb-2";
      description = "Path in the bucket for this instance's backups (`<prefix>/backups`), binary logs (`<prefix>/binlogs`), and the copies that fill replicas (`<prefix>/replicas`). Null means `<namespace>/<instance>`. It must be empty at the first deploy, so give an instance that replaces an old one of the same name a new prefix. Kubernetes clusters that share a bucket need different prefixes too, or each deletes the other's old backups.";
    };
    schedule = lib.mkOption {
      type = lib.types.nonEmptyStr;
      default = "0 0 * * *";
      description = "When to take a backup, in UTC, as five cron fields. The first backup starts right after the first deploy.";
    };
    retention = lib.mkOption {
      type = kix.types.promDuration;
      default = "30d";
      description = "Age at which a backup is deleted from the bucket. The deletion happens after the next backup that succeeds. The operator never deletes archived binary logs: see the package header.";
    };
    compression = lib.mkOption {
      type = lib.types.enum [
        "none"
        "gzip"
        "bzip2"
      ];
      default = "gzip";
      description = "Compression of the backups. Archived binary logs always use gzip.";
    };
    pointInTimeRecovery = lib.mkOption {
      type = lib.types.nullOr lib.types.bool;
      default = null;
      description = "Archive the binary logs to the bucket, so that a restore can pick a moment between two backups. Null turns it on when `replicas` is more than 1. The operator does not support it with one server.";
    };
    timeout = lib.mkOption {
      type = kix.types.promDuration;
      default = "6h";
      description = "Longest time one backup may take. The operator stops a backup that takes longer and starts it again.";
    };
    resources = kix.options.resources {
      requests = {
        cpu = "100m";
        memory = "256Mi";
      };
      limits = {
        cpu = "1";
        memory = "1Gi";
      };
      description = "Resource requests and limits for each container of a backup or restore Job. Each field keeps its default until set, and null removes a default.";
    };
    stagingVolume = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            size = lib.mkOption {
              type = kix.types.quantity;
              example = "50Gi";
              description = "Size of the volume. It must hold one uncompressed copy of the data.";
            };
            storageClass = lib.mkOption {
              type = lib.types.nullOr lib.types.nonEmptyStr;
              default = null;
              description = "StorageClass of the volume. Null takes the class of the data volumes.";
            };
          };
        }
      );
      default = null;
      example = {
        size = "50Gi";
        storageClass = "network";
      };
      description = "Volume on which a backup, a copy for a replica, or a restore is prepared (`stagingStorage`). Null uses the temporary storage of the node that runs the Job, which a large backup can fill. With several servers, choose a class whose volumes attach on every node that runs a server: the Job runs beside a server, and the server can differ from one backup to the next. A restore uses one volume for all servers, one after the other. With a class whose volumes stay on one node or in one zone, the Job of the second server stays Pending. A change replaces the backup objects and leaves the backups in the bucket.";
    };
    extraStorage = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        tls.caSecretKeyRef = {
          name = "s3-ca";
          key = "ca.crt";
        };
      };
      description = "Merged over the S3 settings of every backup object (`storage.s3`), such as a CA certificate (`tls.caSecretKeyRef`) or an encryption key (`ssec.customerKeySecretKeyRef`) from a Secret in this namespace. Refused: `bucket`, `endpoint`, `region`, `prefix`, `accessKeyIdSecretKeyRef`, `secretAccessKeySecretKeyRef`, and `tls.enabled`.";
    };
  };

  restore = lib.mkOption {
    type = lib.types.nullOr (
      lib.types.submodule {
        options = {
          prefix = lib.mkOption {
            type = prefixType;
            example = "shop/mariadb";
            description = "The `backup.prefix` of the instance to restore. It is `<namespace>/<instance>` when that instance did not set one.";
          };
          targetTime = lib.mkOption {
            type = lib.types.nullOr (
              lib.types.strMatching "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:[0-9]{2})"
            );
            default = null;
            example = "2026-12-01T14:30:00Z";
            description = "The moment to restore to, in RFC 3339 form. Null takes the last backup, and with `binaryLogs` every write up to the last archived log or the first change of primary after that backup. The operator cannot replay past a change of primary: it refuses a later `targetTime`, and without one it stops there and reports success.";
          };
          binaryLogs = lib.mkOption {
            type = lib.types.bool;
            description = "Replay the archived binary logs after the backup, up to `targetTime`. Set it to true when the old instance archived them, which an instance with several servers and an `s3Bucket` does by default. Set it to false when it did not, as an instance with one server: the restore then ends at the last backup before `targetTime`. It needs `replicas` of 2 or more, and an `s3Bucket`, because the replicas are filled again after the replay.";
          };
          extraStorage = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
            description = "Like `backup.extraStorage`, for the bucket to restore from. An encrypted backup needs the key it was written with.";
          };
        };
      }
    );
    default = null;
    description = "Fill a new instance from the backups of another one, in the `restoreBucket` dependency, or in `s3Bucket` without one. Set it at the first deploy: the operator refuses to restore over volumes that exist. You can remove it once the instance is ready.";
  };

  existingData = lib.mkOption {
    type = lib.types.nullOr (
      lib.types.submodule {
        options = {
          servers = lib.mkOption {
            type = lib.types.ints.between 1 9;
            description = "How many servers the earlier instance had. `replicas` can be the same or fewer, and one server stays one server.";
          };
          primary = lib.mkOption {
            type = lib.types.ints.between 0 8;
            description = "Number of the server that was the primary, such as 1 for the claim `storage-<instance>-1`. The other servers become its replicas, and data that only they have is lost.";
          };
        };
      }
    );
    default = null;
    example = {
      servers = 3;
      primary = 1;
    };
    description = "Start from the volume claims that an earlier instance of the same name left behind. Without it, mariadb-operator's admission policy refuses to create the MariaDB over them. It has an effect only when the MariaDB is created. Leave it in place afterwards: with several servers, removing it can move the primary to server 0.";
  };

  metrics = kix.options.monitor // {
    image = kix.options.image {
      repository = "docker.io/prom/mysqld-exporter";
      tag = "v0.19.0";
      digest = "sha256:eacb4b18e2ec1e0abdf2d64851b68526c964f6d9cb3e9458fb5d5f5062ea94c1";
      description = "Image of the metrics exporter.";
    };
    resources = kix.options.resources {
      requests = {
        cpu = "50m";
        memory = "32Mi";
      };
      limits = {
        cpu = "500m";
        memory = "128Mi";
      };
      description = "Resource requests and limits for the metrics exporter. Each field keeps its default until set, and null removes a default.";
    };
    maxReplicationLag = lib.mkOption {
      type = kix.types.promDuration;
      default = "1m";
      example = "5m";
      description = "Maximum time a replica may be behind the primary before `MariaDBReplicationLagHigh` fires, as a Prometheus duration.";
    };
    maxBackupAge = lib.mkOption {
      type = lib.types.nullOr kix.types.promDuration;
      default = null;
      example = "15d";
      description = "Maximum age of the last completed backup before `MariaDBBackupMissing` fires, as a Prometheus duration. Null derives it from `backup.schedule` with `kix.schedules.staleAfter` (two periods plus two hours). Must be set when `backup.schedule` has no derivable period.";
    };
  };

  extraSpec = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = {
      nodeSelector.disk = "nvme";
      timeZone = "Europe/Berlin";
    };
    description = "Merged over the `MariaDB` spec. A list here replaces the package's list. `topologySpreadConstraints` and `affinity` replace or add to the placement derived from the availability level, and at `node` and `zone` must still keep the servers on separate nodes or zones (`[K3077]`). Refused, because the package sets them or because it does not support them: the fields that options and dependencies set, `replication.primary.podIndex`, `galera`, `maxScaleRef`, `multiCluster`, `metrics`, `port`, `suspend`, `storage.ephemeral`, `storage.pvcRetentionPolicy`, `storage.volumeClaimTemplate`, and the fields that create a first database and user (`database`, `username`, and the password fields), for which mariadb-database exists.";
  };
}
