# The loki package's options. default.nix holds the package's
# documentation.
{
  lib,
  kix,
  release,
}:
let
  # A day that exists, written YYYY-MM-DD: February 29 only in a leap year.
  calendarDate = lib.types.addCheck (lib.types.strMatching "[0-9]{4}-[0-9]{2}-[0-9]{2}") (
    s:
    let
      part = start: len: lib.toIntBase10 (builtins.substring start len s);
      year = part 0 4;
      month = part 5 2;
      day = part 8 2;
      leap = (lib.mod year 4 == 0 && lib.mod year 100 != 0) || lib.mod year 400 == 0;
      monthDays = [
        31
        (if leap then 29 else 28)
        31
        30
        31
        30
        31
        31
        30
        31
        30
        31
      ];
    in
    month >= 1 && month <= 12 && day >= 1 && day <= builtins.elemAt monthDays (month - 1)
  );

  streamType = lib.types.submodule {
    options = {
      selector = lib.mkOption {
        type = lib.types.strMatching "[{].*[}]";
        example = ''{job="k8s-audit"}'';
        description = "LogQL stream selector containing only label matchers, such as `{job=\"k8s-audit\"}`.";
      };
      period = lib.mkOption {
        type = kix.types.promDuration;
        example = "8760h";
        description = "How long Loki keeps matching streams, as a whole-day Prometheus duration of at least `24h` (such as `\"24h\"`, `\"30d\"`, or `\"8760h\"`).";
      };
      priority = lib.mkOption {
        type = lib.types.int;
        default = 0;
        description = "Precedence when multiple entries match the same stream. Higher numbers win; ties use the shorter `period`.";
      };
    };
  };
in
{
  image = kix.options.image {
    repository = "docker.io/grafana/loki";
    tag = release;
    digest = "sha256:4c86f2ad5003304c8da84d29da2279b04eb999d716f8089c88e4fa4a44b0781e";
    description = "Loki container image. With a bucket, the build refuses a `tag` that names a version before 3.7.0, because Loki releases before 3.7.0 exit at start on `compactor.deletion_marker_object_store_prefix`, which the package then sets. The check reads the tag as a Loki version, so tag an image of your own build with the Loki version it was built from (such as `3.7.11-<suffix>`). A tag that names no version, such as `latest` or a build of a branch, is not checked.";
  };

  settings = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = {
      limits_config.max_query_lookback = "720h";
    };
    description = ''
      Loki configuration (`config.yaml` keys) merged over the package's
      own. A null removes a key the package sets. A list replaces the
      package's list whole, so a new `schema_config.configs` period
      restates the earlier ones. The package locks `auth_enabled` (set
      it with `tenants.enabled`),
      `server.http_listen_port`, `common.path_prefix`, `ingester.wal.dir`,
      `storage_config.tsdb_shipper.active_index_directory`,
      `compactor.working_directory`, `common.storage.filesystem`,
      `common.storage.congestion_control`, `common.storage.object_store`,
      `common.instance_addr`, `common.ring.kvstore`, and
      `common.replication_factor`; setting
      one, or replacing a key above it, fails evaluation. A component's
      own key (for example `ingester.lifecycler.ring`) takes precedence
      over its `common` default in Loki and is not locked. Configure log
      retention with `retention.period` and `retention.streams` instead of
      `limits_config.retention_period` and `limits_config.retention_stream`.

      When `deps.s3Bucket` is set, the package also locks the bucket
      connection and credential keys under `common.storage.s3` (`endpoint`,
      `bucketnames`, `region`, `s3forcepathstyle`, `insecure`,
      `access_key_id`, `secret_access_key`, `session_token`, and `s3`),
      `storage_config.aws`, `storage_config.filesystem`,
      `storage_config.use_thanos_objstore`,
      `compactor.delete_request_store`, and
      `compactor.deletion_marker_object_store_prefix`. It enables
      `ingester.wal.flush_on_shutdown` by default (override it with `false`
      in `settings` if needed). Every `schema_config.configs` period before
      `bucketFrom` must set `object_store = "filesystem"`, one period must
      start on `bucketFrom`, and every period from `bucketFrom` onward must
      set `object_store = "s3"`, except when `schema_config.configs`
      contains no `filesystem` period (for example, when adopting a bucket
      written by another Loki installation), in which case periods before
      `bucketFrom` may also use `object_store = "s3"`. Every bucket period
      must set `store = "tsdb"`, while `filesystem` periods must keep
      `index.prefix = "index_"` and `index.period = "24h"`.

      When `tenants.overrides` is non-empty, the package also locks
      `runtime_config.file`. When `rules` is non-empty, it locks
      `ruler.storage`, `ruler.rule_path`, `ruler.wal.dir`, and
      `storage_config.use_thanos_objstore`; alerting rules with
      `deps.alertmanager` also lock `ruler.alertmanager_url` and
      `ruler.enable_alertmanager_discovery`, and recording rules lock
      `ruler.remote_write.enabled` (plus
      `ruler.remote_write.clients.prometheusServer` when
      `deps.prometheusServer` provides `out.remoteWriteUrl`).

      Loki runs with `-config.expand-env=true`, so `''${NAME}` in a value
      reads the container's env var NAME (set it through `env`); an unset
      variable becomes an empty string. Write `$$` for a literal `$`.
    '';
  };

  extraArgs = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "-log.format=json" ];
    description = ''
      Flags appended after the package's own. Loki applies flags after
      its config file, so the flags that would override a locked
      `settings` path (`-auth.enabled`, `-server.http-listen-port`,
      `-common.path-prefix`, `-ingester.wal-dir`,
      `-tsdb.shipper.active-index-directory`,
      `-compactor.working-directory`, `-common.storage.filesystem.*`,
      `-common.storage.congestion-control.*`,
      `-common.storage.object-store.*`,
      `-common.storage.ring.{instance-addr,store,replication-factor}`),
      `-store.retention`, `-compactor.retention-enabled`,
      `-schema-config-file`, `-config.file`, `-config.expand-env`, and
      `-target` fail evaluation. When `deps.s3Bucket` is set,
      `-common.storage.s3.*`, `-s3.*`, `-object-store.*`,
      `-use-thanos-objstore`, `-local.chunk-directory`,
      `-compactor.delete-request-store`, and
      `-compactor.deletion-marker-object-store-prefix` also fail evaluation.
      `-runtime-config.file` is also rejected when `tenants.overrides` is
      non-empty. When `rules` is non-empty, `-ruler.storage.*`,
      `-ruler.rule-path`, `-ruler.wal.dir`, and `-use-thanos-objstore` are
      rejected, along with `-ruler.alertmanager-url` and
      `-ruler.alertmanager-discovery` (for alerting rules with
      `deps.alertmanager`) and `-ruler.remote-write.enabled` (for recording
      rules).
    '';
  };

  env = kix.options.env;

  storage = {
    size = lib.mkOption {
      type = kix.types.quantity;
      default = "10Gi";
      example = "20Gi";
      description = "Size of each pod's PersistentVolumeClaim when the instance runs several replicas (with `deps.s3Bucket`, above availability `none`). The claim holds the write-ahead log, the index Loki is building and the index it has downloaded, and the compactor's and ruler's working files. One replica mounts the claim of `deps.storage` instead. Kubernetes cannot resize a StatefulSet's `volumeClaimTemplates` in place, so changing `storage.size` does not resize existing claims.";
    };
    storageClassName = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "StorageClass for each pod's claim when the instance runs several replicas. When `null`, Kix uses the `storageClasses` dependency if one is bound, or the cluster's default StorageClass.";
    };
  };

  bucketGuard.image = kix.options.image {
    inherit (kix.healthCheck.runtimes.python.image) repository tag digest;
    description = "Python container image for the `bucket-guard` init container, which runs when `deps.s3Bucket` is set and blocks startup if `bucketFrom` would hide existing logs on the volume claim.";
  };

  bucketFrom = lib.mkOption {
    type = lib.types.nullOr calendarDate;
    default = null;
    example = "2026-12-16";
    description = ''
      First UTC day (`YYYY-MM-DD`) for which Loki stores logs in
      `deps.s3Bucket`. Logs from earlier days stay on the
      PersistentVolumeClaim (under the filesystem schema period starting
      `2024-04-01`) and remain readable until retention deletes them.
      Required when `deps.s3Bucket` is set, and rejected otherwise.

      For a new instance, set any date on or before the first deploy (a date
      on or before `2024-04-01` omits the filesystem schema period). For an
      existing instance with logs on its volume claim, set a future UTC date
      (at least tomorrow). Setting a date that already has logs on the claim
      makes Loki query the bucket for those days instead, hiding the logs on
      the claim. Do not change `bucketFrom` once its date has arrived; the
      `bucket-guard` init container blocks startup if `bucketFrom` would
      hide existing logs.
    '';
  };

  retention = {
    period = lib.mkOption {
      type = kix.types.promDuration;
      default = "168h";
      example = "720h";
      description = "Default log retention period for streams not matched by `retention.streams`, as a whole-day Prometheus duration (such as `\"168h\"` or `\"30d\"`). Set `\"0s\"` to keep logs indefinitely. Sets `limits_config.retention_period`; Loki's compactor deletes expired logs every `compactor.apply_retention_interval`.";
    };
    streams = lib.mkOption {
      type = lib.types.listOf streamType;
      default = [ ];
      example = [
        {
          selector = ''{job="k8s-audit"}'';
          period = "8760h";
          priority = 1;
        }
      ];
      description = "Per-stream retention rules matched by LogQL selector, overriding `retention.period` (for example, keeping audit logs for one year). Sets `limits_config.retention_stream`.";
    };
  };

  tenants = (import ./tenants.nix { inherit lib kix; }).options { inherit streamType; };

  rules = (import ./rules.nix { inherit lib kix; }).options;

  # Loki 3.7.8 with this config, run outside Kubernetes: about 140 MB
  # resident when idle, and a 484 MB peak over 21 minutes of 100 KB/s
  # ingest across 150 streams with 24-hour queries. Unflushed chunks stay
  # in memory for up to two hours, so heavier ingest needs a higher limit;
  # an OOM kill replays the write-ahead log on restart.
  resources = kix.options.resources {
    requests = {
      cpu = "100m";
      memory = "256Mi";
    };
    limits = {
      cpu = "1";
      memory = "1Gi";
    };
  };

  metrics = kix.options.monitor // {
    maxCompactionAge = lib.mkOption {
      type = lib.types.nullOr kix.types.promDuration;
      default = null;
      example = "6h";
      description = "How long Loki may go without a successful compaction, or with retention on, a successful retention run, before LokiCompactionStale or LokiRetentionStale fires, as a Prometheus duration. Null derives each rule's threshold from the merged settings: twice `compactor.compaction_interval` (or `compactor.apply_retention_interval` for retention) plus one hour, and at least 3h, the Loki mixin's threshold. At the default 10m interval both are 3h.";
    };
    requestErrorRatio = lib.mkOption {
      type = lib.types.numbers.between 0 1;
      default = 0.1;
      example = 0.05;
      description = "Share of a route's HTTP requests that may answer 5xx before LokiRequestErrors fires. The default is the Loki mixin's.";
    };
    requestErrorMinRate = lib.mkOption {
      type = lib.types.numbers.nonnegative;
      default = 0.1;
      example = 1;
      description = "Requests per second a route must serve before LokiRequestErrors considers its error ratio, so a few failures on a rarely used route do not fire it.";
    };
  };
  healthCheck = kix.options.healthCheck;
}
