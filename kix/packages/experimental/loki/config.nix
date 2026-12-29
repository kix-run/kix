# The config.yaml a Loki package renders, and the checks around it: the
# built-in settings with or without a bucket, the paths and flags
# `settings` and `extraArgs` may not touch, the schema and retention
# checks, and the merge of `settings` over the built-in settings.
# ../loki/default.nix holds the package's documentation.
#
# `ring`, an argument of `mergeSettings`, is what the importing package
# decides about how its components find each other:
#   instanceAddr       `common.instance_addr`, the address each process
#                      registers in the ring
#   kvstore            `common.ring.kvstore`
#   replicationFactor  `common.replication_factor`
#   addresses          settings naming the addresses components dial,
#                      merged into the built-in settings and locked
{
  scope,
  lib,
  kix,
  httpPort,
  dataPath,
}:
let
  # The start of the package's filesystem schema period. Every instance
  # deployed without a bucket keeps its logs under it.
  filesystemFrom = "2024-04-01";

  schemaPeriod = from: objectStore: {
    inherit from;
    store = "tsdb";
    object_store = objectStore;
    schema = "v13";
    index = {
      prefix = "index_";
      period = "24h";
    };
  };

  # Return the bucket Loki stores its logs in, or null without an s3Bucket
  # dependency: the dependency's `out` and the day the bucket's period
  # starts. Refuse a dependency without `bucketFrom`, and the reverse.
  bucketOf =
    config: s3Bucket:
    if s3Bucket == null then
      if config.bucketFrom != null then
        scope.fail {
          option = "bucketFrom";
          message = "bucketFrom is set, but this instance has no s3Bucket dependency, so Loki has no bucket to store logs in.";
          fix = "Connect deps.s3Bucket to an s3Bucket provider (such as a garage-bucket instance or a kix.mkImport), or remove bucketFrom.";
        }
      else
        null
    else if config.bucketFrom == null then
      scope.fail {
        dependency = "s3Bucket";
        message = "s3Bucket is bound to ${s3Bucket._meta.namespaceName or "?"}/${
          s3Bucket._meta.instanceName or "?"
        }, but bucketFrom is not set. Kix cannot choose a start date automatically because a past date hides any logs already stored on the volume claim.";
        fix = "Set bucketFrom (\"YYYY-MM-DD\", in UTC) to the first day Loki should store in the bucket: the deploy date or earlier for a new instance, or at least tomorrow (UTC) if the volume claim already holds logs. If that bucket is meant for another workload, set aliases on the bucket instance so it does not bind as s3Bucket.";
      }
    # Loki lists and reads chunks and the index, writes both, and the
    # compactor deletes and rewrites them, so the key needs read and write.
    # A provider that does not say (no `permissions`, or a right left out)
    # is accepted.
    else if
      (s3Bucket.out.permissions.read or true) == false
      || (s3Bucket.out.permissions.write or true) == false
    then
      let
        missing = lib.filter (right: (s3Bucket.out.permissions.${right} or true) == false) [
          "read"
          "write"
        ];
      in
      scope.fail {
        id = "K4119";
        dependency = "s3Bucket";
        message = "deps.s3Bucket (${s3Bucket._meta.namespaceName or "?"}/${
          s3Bucket._meta.instanceName or "?"
        }) has permissions.${lib.concatStringsSep " and permissions." missing} = false. Loki reads and writes chunks and its index in the bucket, and its compactor deletes them, so it cannot run with this key.";
        fix = "Connect deps.s3Bucket to the garage-bucket instance that writes this bucket, or set permissions.read = true and permissions.write = true on this one.";
      }
    # Loki keeps its index files and loki_cluster_seed.json in the bucket
    # for as long as the store lives, and a rule over the whole bucket
    # deletes them by age (operations/storage/retention.md upstream). A
    # provider that does not say (no `expireAfterDays`) is accepted.
    else if (s3Bucket.out.expireAfterDays or null) != null then
      scope.fail {
        id = "K1846";
        dependency = "s3Bucket";
        message = "deps.s3Bucket (${s3Bucket._meta.namespaceName or "?"}/${
          s3Bucket._meta.instanceName or "?"
        }) has expireAfterDays = ${toString s3Bucket.out.expireAfterDays}, so the store deletes every object in the bucket after that many days. That deletes Loki's index files and its cluster seed too, so older logs can no longer be read and the store breaks.";
        fix = "Disable object expiry on the bucket (on garage-bucket, remove lifecycle.expireAfterDays or set it to null), or connect deps.s3Bucket to a separate bucket without object expiry. To expire old logs, set retention.period or retention.streams on this loki instance instead.";
      }
    else
      {
        inherit (s3Bucket) out;
        from = config.bucketFrom;
        # A bucket period starting on or before the filesystem period
        # replaces it.
        keepsFilesystem = config.bucketFrom > filesystemFrom;
      };

  # Return the paths of every leaf in `attrs`.
  leafPaths =
    attrs:
    lib.concatLists (
      lib.mapAttrsToList (
        k: v: if builtins.isAttrs v && v != { } then map (p: [ k ] ++ p) (leafPaths v) else [ [ k ] ]
      ) attrs
    );

  # Return the built-in settings, with the settings in `extra` (from
  # tenants.nix and rules.nix) merged over them.
  builtinConfig =
    {
      config,
      bucket,
      ring,
      extra,
    }:
    let
      onBucket = bucket != null;
      keepsFilesystem = !onBucket || bucket.keepsFilesystem;
    in
    lib.foldl lib.recursiveUpdate (
      {
        auth_enabled = config.tenants.enabled;
        server = {
          http_listen_port = httpPort;
          grpc_listen_port = 9095;
          log_level = "info";
        };
        common = {
          instance_addr = ring.instanceAddr;
          path_prefix = dataPath;
          replication_factor = ring.replicationFactor;
          ring.kvstore = ring.kvstore;
          # Loki allows one store under `common.storage`. It copies the S3
          # settings to `storage_config.aws`, which every bucket period reads.
          storage =
            if onBucket then
              {
                # No key here: Loki's S3 client reads AWS_ACCESS_KEY_ID and
                # AWS_SECRET_ACCESS_KEY from the environment when
                # access_key_id is empty (buildS3Client in
                # pkg/storage/chunk/client/aws/s3_storage_client.go).
                s3 = {
                  endpoint = bucket.out.url;
                  bucketnames = bucket.out.bucket;
                  inherit (bucket.out) region;
                  s3forcepathstyle = bucket.out.pathStyle or false;
                };
              }
            else
              {
                filesystem = {
                  chunks_directory = "${dataPath}/chunks";
                  rules_directory = "${dataPath}/rules";
                };
              };
        };
        schema_config.configs =
          lib.optional keepsFilesystem (schemaPeriod filesystemFrom "filesystem")
          ++ lib.optional onBucket (schemaPeriod bucket.from "s3");
        limits_config = {
          retention_period = config.retention.period;
          allow_structured_metadata = true;
          volume_enabled = true;
        }
        // lib.optionalAttrs (config.retention.streams != [ ]) {
          retention_stream = config.retention.streams;
        };
        compactor = {
          retention_enabled = true;
          delete_request_store = if onBucket then "s3" else "filesystem";
        }
        // lib.optionalAttrs onBucket {
          # Chunks the compactor has marked for deletion are recorded in the
          # bucket, so a new claim still deletes them. Loki moves markers it
          # finds on the claim there at start (pkg/compactor/compactor.go).
          deletion_marker_object_store_prefix = "deletion-markers/";
        };
        # The answers to log and metric queries, and beside them those about
        # index statistics, volumes, series, and labels. Each of the five
        # kinds has a cache of this size in memory.
        query_range = {
          cache_results = true;
          results_cache.cache.embedded_cache = {
            enabled = true;
            max_size_mb = 50;
          };
        };
        # Grafana's Logs Drilldown app reads detected patterns from here.
        pattern_ingester.enabled = true;
        analytics.reporting_enabled = false;
      }
      # With a bucket, a pod that stops normally writes its chunks there, so
      # a claim lost later loses nothing that pod held.
      // lib.optionalAttrs onBucket {
        ingester.wal.flush_on_shutdown = true;
      }
      # The filesystem period beside a bucket one: `common.storage` holds the
      # bucket, so the filesystem store is set here, on the same directory.
      // lib.optionalAttrs (onBucket && keepsFilesystem) {
        storage_config.filesystem.directory = "${dataPath}/chunks";
      }
    ) ([ ring.addresses ] ++ extra);

  lockedPaths =
    { onBucket, ring }:
    [
      # Consumers read whether to send a tenant from the instance's `out`.
      {
        path = [ "auth_enabled" ];
        use = "tenants.enabled";
      }
      # The Services, the probes, and `out` use httpPort.
      [
        "server"
        "http_listen_port"
      ]
      # Every path Loki writes derives from `path_prefix` on the claim. The
      # only other writable path is the /tmp emptyDir, which a restart
      # empties, so these may not point elsewhere.
      [
        "common"
        "path_prefix"
      ]
      [
        "ingester"
        "wal"
        "dir"
      ]
      [
        "storage_config"
        "tsdb_shipper"
        "active_index_directory"
      ]
      [
        "compactor"
        "working_directory"
      ]
      [
        "common"
        "storage"
        "filesystem"
      ]
      # Loki's applyStorageConfig (pkg/loki/config_wrapper.go) assigns the
      # last storage block it finds, so either of these replaces the store
      # above without a word.
      [
        "common"
        "storage"
        "congestion_control"
      ]
      [
        "common"
        "storage"
        "object_store"
      ]
    ]
    # The ring defaults for every component, which the importing package
    # decides.
    # A component's own ring keys (`ingester.lifecycler.ring`) take
    # precedence over `common` in Loki and are not locked.
    ++ [
      [
        "common"
        "instance_addr"
      ]
      [
        "common"
        "ring"
        "kvstore"
      ]
      [
        "common"
        "replication_factor"
      ]
    ]
    ++ leafPaths ring.addresses
    ++ lib.optionals onBucket (
      # The bucket, its address, and its key come from deps.s3Bucket. The
      # key is read from the environment, so none may be written here.
      map (key: [
        "common"
        "storage"
        "s3"
        key
      ]) (bucketAddressNames ++ bucketKeyNames)
      ++ [
        # Loki replaces `storage_config.aws` with `common.storage.s3`, so a
        # value here would be dropped without a word.
        [
          "storage_config"
          "aws"
        ]
        [
          "storage_config"
          "filesystem"
        ]
        # This switches every store to `storage_config.object_store`, away
        # from the bucket above.
        [
          "storage_config"
          "use_thanos_objstore"
        ]
        [
          "compactor"
          "delete_request_store"
        ]
        [
          "compactor"
          "deletion_marker_object_store_prefix"
        ]
      ]
    );

  # Loki applies flags after the config file, so a flag that sets a locked
  # path overrides it.
  ownedFlags =
    {
      onBucket,
      overridesOn,
    }:
    let
      locks = path: names: {
        inherit names;
        reason = "it overrides ${path} in config.yaml, which this package sets itself.";
      };
      # The flags refused since change record K1417, whose errors carry it.
      since1417 = group: group // { id = "K1417"; };
    in
    [
      (locks "auth_enabled" [ "-auth.enabled" ])
      (locks "server.http_listen_port" [ "-server.http-listen-port" ])
      (locks "common.path_prefix" [ "-common.path-prefix" ])
      (since1417 (locks "ingester.wal.dir" [ "-ingester.wal-dir" ]))
      (since1417 (
        locks "storage_config.tsdb_shipper.active_index_directory" [
          "-tsdb.shipper.active-index-directory"
        ]
      ))
      (since1417 (locks "compactor.working_directory" [ "-compactor.working-directory" ]))
      (locks "common.storage.filesystem" [
        "-common.storage.filesystem.chunk-directory"
        "-common.storage.filesystem.rules-directory"
      ])
      (since1417 {
        families = [
          "-common.storage.congestion-control"
          "-common.storage.object-store"
        ];
        reason = "it overrides the storage backend this package configures (use deps.s3Bucket and bucketFrom for S3 storage).";
      })
      (since1417 {
        names = [
          "-store.retention"
          "-compactor.retention-enabled"
        ];
        reason = "it overrides the retention settings this package validates (use retention.period, retention.streams, or settings.compactor.retention_enabled instead).";
      })
      (since1417 {
        names = [ "-schema-config-file" ];
        reason = "it replaces schema_config in config.yaml, bypassing the package's storage period checks (configure extra periods in settings.schema_config.configs instead).";
      })
      (locks "common.instance_addr" [ "-common.storage.ring.instance-addr" ])
      (locks "common.ring.kvstore" [ "-common.storage.ring.store" ])
      (locks "common.replication_factor" [ "-common.storage.ring.replication-factor" ])
    ]
    ++ lib.optionals onBucket [
      {
        # `-s3.*` sets `storage_config.aws`, and `-object-store.*` the
        # store `-use-thanos-objstore` switches to.
        families = [
          "-common.storage.s3"
          "-s3"
          "-object-store"
        ];
        names = [
          "-use-thanos-objstore"
          "-local.chunk-directory"
          "-compactor.delete-request-store"
          "-compactor.deletion-marker-object-store-prefix"
        ];
        reason = "it overrides the S3 bucket settings configured from deps.s3Bucket (configure the bucket on the deps.s3Bucket provider, or set HTTP tuning under settings.common.storage.s3).";
      }
    ]
    ++ lib.optional overridesOn (locks "runtime_config.file" [ "-runtime-config.file" ]);

  # Refuse schema periods that would read or write the wrong store. With a
  # bucket, one period starts on `bucketFrom`, and every period from then on
  # is in the bucket. Loki names its S3 store either "s3" or "aws".
  #
  # The periods before `bucketFrom` are on the claim when the instance has
  # a filesystem period. Without one they may be TSDB periods in the
  # bucket, so an instance can read a bucket another Loki wrote; the
  # bucket-guard init container then refuses a claim that holds filesystem
  # logs. Every bucket period uses the TSDB store, because Loki 4.0 removes
  # BoltDB.
  checkSchema =
    bucket: merged:
    let
      configs = merged.schema_config.configs or [ ];
      storeOf = p: p.object_store or null;
      fromOf = p: toString (p.from or "");
      inBucket =
        p:
        builtins.elem (storeOf p) [
          "s3"
          "aws"
        ];
      onClaim = p: storeOf p == "filesystem";
      hasFilesystem = builtins.any onClaim configs;
      wrong = builtins.filter (
        p: if hasFilesystem && fromOf p < bucket.from then !(onClaim p) else !(inBucket p)
      ) configs;
      notTsdb = builtins.filter (p: inBucket p && (p.store or null) != "tsdb") configs;
      startsOnTime = builtins.any (p: fromOf p == bucket.from && inBucket p) configs;
      # bucket-guard.py finds the filesystem store's tables by the name
      # `index_<day>`, so every filesystem period keeps the package's prefix
      # and its 24h tables.
      renamed = builtins.filter (
        p: onClaim p && ((p.index.prefix or null) != "index_" || (p.index.period or null) != "24h")
      ) configs;
      schemaRule =
        if hasFilesystem then
          "Every period before ${bucket.from} must set object_store = \"filesystem\", one period must start on ${bucket.from} with object_store = \"s3\" (or \"aws\"), and every later period must also use \"s3\" (or \"aws\")"
        else
          "Because no period uses object_store = \"filesystem\", every period must set object_store = \"s3\" (or \"aws\") and at least one period must start on ${bucket.from}";
    in
    if bucket == null then
      merged
    else if notTsdb != [ ] then
      scope.fail {
        option = "settings.schema_config.configs";
        id = "K5155";
        message = "settings.schema_config.configs contains bucket periods whose store is not \"tsdb\": ${builtins.toJSON notTsdb}. When deps.s3Bucket is set, every bucket period must use store = \"tsdb\" (Loki 4.0 removes boltdb-shipper).";
        fix = "Set store = \"tsdb\" and schema = \"v13\" on every bucket period in settings.schema_config.configs. If you are adopting a bucket written with boltdb-shipper, migrate that Loki installation to TSDB before moving the bucket to this package.";
      }
    else if renamed != [ ] then
      scope.fail {
        option = "settings.schema_config.configs";
        message = "settings.schema_config.configs has periods with object_store = \"filesystem\" whose index.prefix is not \"index_\" or whose index.period is not \"24h\": ${builtins.toJSON renamed}. With deps.s3Bucket, the check that runs before Loki starts (the bucket-guard init container) finds the filesystem index tables on the PersistentVolumeClaim only under that prefix and period.";
        fix = "Set index = { prefix = \"index_\"; period = \"24h\"; } on every entry with object_store = \"filesystem\" in settings.schema_config.configs. Renaming the index of a period that already holds logs hides them, so do this only for a period that holds none.";
      }
    else if wrong == [ ] && startsOnTime then
      merged
    else
      scope.fail {
        option = "settings.schema_config.configs";
        message = "settings.schema_config.configs does not match bucketFrom (\"${bucket.from}\"). ${schemaRule}. Invalid or incomplete periods: ${
          builtins.toJSON (if wrong != [ ] then wrong else configs)
        }.";
        fix = "If this instance started on a PersistentVolumeClaim, include the built-in filesystem period (from = \"${filesystemFrom}\", object_store = \"filesystem\") before ${bucket.from}, and set object_store = \"s3\" on a period starting at ${bucket.from} and on any later periods. To adopt a bucket written by another Loki installation, omit the filesystem period, copy that installation's TSDB periods into settings.schema_config.configs, and set bucketFrom to the start date of its first period.";
      };

  # The `retention` options own these paths.
  retentionPaths = [
    "retention_period"
    "retention_stream"
  ];

  # Refuse retention periods Loki refuses at start, and periods that are
  # not whole days. A stream's period is at least a day (Limits.Validate
  # in pkg/validation/limits.go). The whole-day rule is this package's:
  # Loki 3.7.11 expires chunk by chunk (pkg/compactor/retention/
  # expiration.go), and its docs ask for a multiple of the index period
  # only for the deprecated Table Manager (housekeeping). `option` is the
  # path of the retention option set, and a null `period` is left to the
  # default.
  retentionProblems =
    {
      option,
      period,
      streams,
    }:
    let
      day = 24 * 3600;
      seconds = kix.durations.toSeconds;
      short = builtins.filter (s: seconds s.period < day) streams;
      partDays = builtins.filter (
        s: seconds s.period >= day && lib.mod (seconds s.period) day != 0
      ) streams;
    in
    lib.optional (period != null && lib.mod (seconds period) day != 0) {
      option = "${option}.period";
      message = "${option}.period is \"${period}\", which is not a whole number of days. This package takes retention periods in whole days.";
      fix = "Set ${option}.period to a whole number of days (such as \"168h\" or \"30d\"), or to \"0s\" to keep logs indefinitely.";
    }
    ++ map (s: {
      option = "${option}.streams";
      message = "The ${option}.streams entry for ${s.selector} sets period = \"${s.period}\", which is less than 24 hours. Loki rejects per-stream retention periods shorter than 24h.";
      fix = "Set period on that entry to a multiple of 24h (at least \"24h\", such as \"24h\" or \"7d\").";
    }) short
    ++ map (s: {
      option = "${option}.streams";
      message = "The ${option}.streams entry for ${s.selector} sets period = \"${s.period}\", which is not a whole number of days. This package takes retention periods in whole days.";
      fix = "Set period on that entry to a whole number of days (a multiple of 24h, such as \"48h\" or \"8760h\").";
    }) partDays;

  # The keys of `common.storage.s3` that the s3Bucket dependency fills:
  # the key itself, which Loki reads from the environment, and the
  # bucket's address.
  bucketKeyNames = [
    "access_key_id"
    "secret_access_key"
    "session_token"
  ];
  bucketAddressNames = [
    "s3"
    "endpoint"
    "bucketnames"
    "region"
    "s3forcepathstyle"
    "insecure"
  ];

  # Data paths that could leave the claim, and storage blocks Loki applies
  # over the package's store. Refused with K1417 before the merge, so the
  # error names the change record.
  newlyLockedPaths = [
    [
      "ingester"
      "wal"
      "dir"
    ]
    [
      "storage_config"
      "tsdb_shipper"
      "active_index_directory"
    ]
    [
      "compactor"
      "working_directory"
    ]
    [
      "common"
      "storage"
      "congestion_control"
    ]
    [
      "common"
      "storage"
      "object_store"
    ]
  ];

  # The first Loki release that accepts every key the built-in settings
  # write: Loki 3.6.23 and older exit at start on
  # `compactor.deletion_marker_object_store_prefix`, which the bucket
  # settings set. Without a bucket, 3.4.6 to 3.6.23 accept the config.
  markerSince = "3.7.0";

  # Refuse an `image.tag` that names a Loki release older than
  # `markerSince` when `merged` sets the deletion marker prefix. A tag that
  # names no version, such as `latest` or a build of a branch, passes.
  checkImage =
    image: merged:
    let
      version = kix.image.version image;
      # A prerelease of 3.7.0 counts as 3.7.0.
      release = if version == null then null else builtins.head (lib.splitString "-" version);
    in
    if
      release != null
      && (merged.compactor or { }) ? deletion_marker_object_store_prefix
      && kix.versionAtLeast release markerSince == false
    then
      scope.fail {
        option = "image.tag";
        message = "image.tag is \"${image.tag}\", which names a version before ${markerSince}. Loki releases before ${markerSince} exit at start on `compactor.deletion_marker_object_store_prefix`, which this instance's config.yaml sets.";
        fix = "Set image.tag to Loki ${markerSince} or later, or remove image.tag to run the package's own release. For an image built from Loki ${markerSince} or later under a version of its own, tag it with the Loki version it was built from, such as \"3.7.11-<suffix>\", or with a tag that names no version.";
      }
    else
      merged;

  # Return the rendered config.yaml: `settings` over `builtinConfig`, nulls
  # removed. Each of `parts` (from tenants.nix and rules.nix) adds
  # `settings` to the built-in ones, `locked` paths, `problems` to refuse
  # with, and `retentions`, each `{ option; period; streams; }` for the
  # retention checks.
  mergeSettings =
    {
      config,
      bucket,
      ring,
      parts,
    }:
    let
      partsOf = field: builtins.concatMap (p: p.${field} or [ ]) parts;
      retentions = [
        {
          option = "retention";
          inherit (config.retention) period streams;
        }
      ]
      ++ partsOf "retentions";
      inSettings = builtins.filter (k: config.settings.limits_config or { } ? ${k}) retentionPaths;
      problems = partsOf "problems" ++ builtins.concatMap retentionProblems retentions;
      retentionOff = (config.settings.compactor.retention_enabled or null) == false;
      withStreams = builtins.filter (r: r.streams != [ ]) retentions;
      s3Settings = config.settings.common.storage.s3 or { };
      inlineKeys = builtins.filter (k: builtins.isAttrs s3Settings && s3Settings ? ${k}) bucketKeyNames;
      inlineAddress = builtins.filter (
        k: builtins.isAttrs s3Settings && s3Settings ? ${k}
      ) bucketAddressNames;
      newlyLocked = builtins.filter (path: lib.hasAttrByPath path config.settings) newlyLockedPaths;
    in
    if problems != [ ] then
      scope.fail problems
    else if retentionOff && withStreams != [ ] then
      let
        where = "${(builtins.head withStreams).option}.streams";
      in
      scope.fail {
        option = where;
        message = "${where} configures per-stream expiration, but settings.compactor.retention_enabled is false, so Loki would never delete expired logs.";
        fix = "Remove settings.compactor.retention_enabled = false (retention is enabled by default), or remove ${where}.";
      }
    else if inSettings != [ ] then
      scope.fail {
        id = "K8214";
        option = "settings.limits_config";
        message = "settings sets limits_config.${builtins.head inSettings}, which is now configured through the retention options so Kix can validate retention durations at build time.";
        fix = "Remove it from settings.limits_config, and set retention.period (for limits_config.retention_period) or retention.streams (for limits_config.retention_stream).";
      }
    else if newlyLocked != [ ] then
      scope.fail {
        id = "K1417";
        option = "settings";
        message = "settings sets ${lib.concatStringsSep "." (builtins.head newlyLocked)}, which this package locks so Loki cannot move working files off the PersistentVolumeClaim or override the package's storage backend.";
        fix = "Remove it from settings. To store logs in an S3 bucket, connect deps.s3Bucket and set bucketFrom.";
      }
    else if bucket != null && inlineKeys != [ ] then
      scope.fail {
        option = "settings.common.storage.s3";
        message = "settings sets common.storage.s3.${builtins.head inlineKeys}, which would place S3 credentials in the plain-text ConfigMap. This package injects AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY from deps.s3Bucket instead.";
        fix = "Remove it from settings, and store the access key in the Secret provided by deps.s3Bucket's credentials.";
      }
    else if bucket != null && inlineAddress != [ ] then
      scope.fail {
        option = "settings.common.storage.s3";
        message = "settings sets common.storage.s3.${builtins.head inlineAddress}, which this package configures automatically from deps.s3Bucket.";
        fix = "Remove it from settings. To change the bucket or endpoint, configure the provider bound to deps.s3Bucket.";
      }
    else
      checkImage config.image (
        checkSchema bucket (
          lib.filterAttrsRecursive (_: v: v != null) (
            kix.mergeGuarded
              {
                inherit scope;
                option = "settings";
                locked =
                  lockedPaths {
                    onBucket = bucket != null;
                    inherit ring;
                  }
                  ++ partsOf "locked";
              }
              (builtinConfig {
                inherit config bucket ring;
                extra = map (p: p.settings or { }) parts;
              })
              config.settings
          )
        )
      );
in
{
  inherit
    bucketOf
    filesystemFrom
    mergeSettings
    ownedFlags
    ;
}
