# Tests for kix/packages/experimental/loki and the kix/lib behaviour it relies on:
# kix.mergeGuarded refuses an override that replaces an ancestor of a locked
# path, and the package's alert rules render as their settings, limits, and
# dependencies say. With an s3Bucket dependency (a kix.mkImport stand-in),
# the config stores chunks and index in the bucket from `bucketFrom`, the
# key reaches Loki only through env, and the settings, flags, and env that
# would move storage away from the bucket are refused. The retention
# options render Loki's limits and refuse what Loki refuses. Loki runs in
# namespace `logs`, the prometheus stub in `monitoring`.

{
  lib,
  kixlib,
  eval,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  alertRulesOf,
  allSelect,
  prometheusStub,
  storageClassImport,
  netpolOn,
  k8s,
  ...
}:

let
  merge = kixlib.mergeGuarded {
    scope.fail = kixlib.fail;
    option = "settings";
    locked = [
      [
        "a"
        "b"
      ]
    ];
  } { a.b = "locked"; };

  fails = overrides: !(builtins.tryEval (builtins.deepSeq (merge overrides) true)).success;

  lokiPackage = import ../../../packages/experimental/loki;
  pvcPackage = import ../../../packages/stable/persistent-volume-claim;
  secretPackage = import ../../../packages/stable/secret;

  # The instances of a Loki in namespace `ns` with `config`, and with
  # `bucket` true, an s3Bucket stand-in and its key beside it.
  lokiInstances =
    ref: ns:
    {
      config ? { },
      bucket ? false,
      url ? "https://s3.example.net",
      # The stand-in's `expireAfterDays` and `permissions`: "absent" leaves
      # the field out.
      expireAfterDays ? "absent",
      permissions ? "absent",
      # More instances in the namespace, such as an alertmanager stand-in.
      extra ? { },
      # The loki instance's own `deps`.
      deps ? { },
      # With `bucket`, run several replicas at the cluster's level (node)
      # on claims of their own. Otherwise a bucket-backed Loki is held at
      # one replica beside the `storage` claim.
      replicated ? false,
      # The loki instance's availability, when it is not the above.
      availability ? null,
      # Bind the `standard` class import as the storageClasses dependency.
      storageClasses ? false,
    }:
    extra
    // lib.optionalAttrs (!replicated) {
      storage = {
        package = pvcPackage;
        config = {
          size = "1Gi";
          storageClassName = "standard";
        };
      };
    }
    // {
      standard-class = storageClassImport "standard";
      loki = {
        package = lokiPackage;
        inherit config;
        deps =
          deps
          // lib.optionalAttrs bucket { s3Bucket = ref.${ns}.logs-bucket; }
          // lib.optionalAttrs storageClasses { storageClasses = ref.${ns}.standard-class; };
      }
      // (
        if availability != null then
          { inherit availability; }
        else
          lib.optionalAttrs (bucket && !replicated) { availability = "none"; }
      );
    }
    // lib.optionalAttrs bucket {
      logs-bucket-key = {
        package = secretPackage;
        config.stringData = {
          accessKeyId = "GK0123456789abcdef01234567";
          secretAccessKey = "not-a-real-secret-0123456789abcdef";
        };
      };
      # A bucket outside the cluster: no pathStyle, as an import may omit it.
      logs-bucket.package = eval.mkImport {
        scope = "namespace";
        out = {
          inherit url;
          bucket = "logs-${ns}";
          region = "eu-west-1";
          credentials = ref.${ns}.logs-bucket-key;
        }
        // lib.optionalAttrs (expireAfterDays != "absent") { inherit expireAfterDays; }
        // lib.optionalAttrs (permissions != "absent") { inherit permissions; };
      };
    };

  lokiCluster =
    args:
    mkCluster [
      (
        { ref, ... }:
        {
          instances.logs = lokiInstances ref "logs" args;
        }
      )
    ];

  lokiFails = args: evalFails (lokiCluster args);

  # The evaluator loaded so that `scope.fail` returns `{ thrown = ...; }`.
  # Loki's settings check then renders that record into its ConfigMap, so
  # a test reads the refusal's fields there.
  helpers = import ../caught.nix { inherit lib; };
  evalCaughtFull = helpers.loadCaughtFull ../../eval {
    inherit lib k8s;
    self = ../../../..;
    kixlib = caughtLib // {
      # A caught refusal is a value, so the checks after the merge still run.
      # They need the built-in settings beside it.
      mergeGuarded =
        args: base: overrides:
        let
          merged = caughtLib.mergeGuarded args base overrides;
        in
        if merged ? thrown then base // merged else merged;
    };
  };
  caughtLib = helpers.loadCaughtFull ../../vocab { inherit lib; };
  refusalOf =
    args:
    let
      cluster = evalCaughtFull.buildCluster {
        name = "test";
        modules = [
          (
            { ref, ... }:
            {
              instances.logs = lokiInstances ref "logs" args;
            }
          )
        ];
      };
      cm = byName "loki-config" (ofKind "ConfigMap" cluster.rawManifests);
    in
    builtins.head (helpers.records (builtins.fromJSON cm.data."config.yaml").thrown);

  # The refusal of a flag in `extraArgs`, which kix.mergeArgs renders into
  # the container's `args` under the caught evaluator.
  flagRefusalOf =
    args:
    let
      cluster = evalCaughtFull.buildCluster {
        name = "test";
        modules = [
          (
            { ref, ... }:
            {
              instances.logs = lokiInstances ref "logs" args;
            }
          )
        ];
      };
      sts = byName "loki" (ofKind "StatefulSet" cluster.rawManifests);
    in
    builtins.head (helpers.records (builtins.head sts.spec.template.spec.containers).args.thrown);

  # The manifests of a Loki with `args` under default-deny network policy.
  netpolManifests =
    args:
    manifests (mkCluster [
      netpolOn
      (
        { ref, ... }:
        {
          instances.logs = lokiInstances ref "logs" args;
        }
      )
    ]);

  # The rendered config.yaml and the Loki container of a cluster.
  lokiConfig =
    ms: builtins.fromJSON (byName "loki-config" (ofKind "ConfigMap" ms)).data."config.yaml";
  lokiContainer =
    ms: builtins.head (byName "loki" (ofKind "StatefulSet" ms)).spec.template.spec.containers;

  withBucket = config: {
    bucket = true;
    config = {
      bucketFrom = "2026-01-01";
    }
    // config;
  };

  # A Loki on a bucket with no filesystem period, at the test cluster's
  # level (`node`), so it runs several replicas on claims of their own.
  replicatedWith = config: {
    bucket = true;
    replicated = true;
    config = {
      bucketFrom = "2024-01-01";
    }
    // config;
  };

  # An Alertmanager and a remote-write store outside the cluster, as the
  # alertmanager and victoria-metrics-cluster packages publish them.
  alertmanagerStub = out: {
    alertmanager = {
      package = eval.mkImport {
        scope = "namespace";
        inherit out;
      };
    };
  };
  amOut = {
    portName = "web";
    fqdn = "alertmanager.logs.svc.cluster.local";
  };
  remoteWriteStub = out: {
    metrics-store = {
      package = eval.mkImport {
        scope = "namespace";
        inherit out;
      };
      aliases = [ "prometheusServer" ];
    };
  };
  rwOut.remoteWriteUrl = "http://vminsert.metrics.example.net:8480/insert/0/prometheus/api/v1/write";

  alertRule = {
    alert = "Errors";
    expr = ''sum(rate({app="shop"} |= "error" [5m])) > 1'';
    "for" = "5m";
    labels.severity = "warning";
    annotations.summary = "Errors.";
  };
  recordRule = {
    record = "shop:errors:rate5m";
    expr = ''sum(rate({app="shop"} |= "error" [5m]))'';
  };
  # `rules` with one file of one group holding `rs` for each tenant.
  rulesFor =
    tenants: rs:
    lib.genAttrs tenants (_: {
      shop.groups = [
        {
          name = "shop";
          rules = rs;
        }
      ];
    });

  # The runtime config, the ConfigMap names, and the Loki container of a
  # cluster.
  runtimeOf =
    ms:
    let
      cm = byName "loki-runtime" (ofKind "ConfigMap" ms);
    in
    if cm == null then null else builtins.fromJSON cm.data."runtime.yaml";
  lokiPod = ms: (byName "loki" (ofKind "StatefulSet" ms)).spec.template;

  # The `loki-alerts` rules of a Loki instance with `config`, beside the
  # prometheus stub unless `prometheus` is false.
  rulesOf =
    {
      config ? { },
      prometheus ? true,
    }:
    alertRulesOf "PrometheusRule" "loki" (
      manifests (mkCluster [
        {
          instances.logs = {
            storage = {
              package = pvcPackage;
              config = {
                size = "1Gi";
                storageClassName = "standard";
              };
            };
            standard-class = storageClassImport "standard";
            loki = {
              package = lokiPackage;
              inherit config;
            };
          };
        }
        (lib.optionalAttrs prometheus {
          instances.monitoring.prometheus.package = prometheusStub;
        })
      ])
    );
in
{
  # `{ a = null; }`, `{ a = 1; }` and `{ a.b = …; }` each replace the locked
  # `a.b` and throw; `{ a.c = 1; }` leaves it in place and merges.
  loki-mergeGuarded-null-ancestor =
    let
      sibling = merge { a.c = 1; };
    in
    (
      fails { a = null; }
      && fails { a = 1; }
      && fails { a.b = "other"; }
      &&
        sibling == {
          a = {
            b = "locked";
            c = 1;
          };
        }
    )
    || throw "mergeGuarded ancestors: a = null ${
      if fails { a = null; } then "throws" else "passes"
    }, a = 1 ${
      if fails { a = 1; } then "throws" else "passes"
    }, a.c = 1 gives ${builtins.toJSON sibling}";

  # The rules select on the Service and render only with a prometheus
  # dependency and metrics on. The two disk rules need the write-ahead log
  # on and `ingester.wal.disk_full_threshold` above 0, LokiRetentionStale
  # needs `compactor.retention_enabled`, and LokiMemoryNearLimit needs a
  # memory limit.
  loki-alerts =
    let
      on = rulesOf { };
      disk = [
        "LokiDiskNearlyFull"
        "LokiIngestionRefusedDiskFull"
      ];
      hasAll = names: rules: lib.all (n: rules ? ${n}) names;
      hasNone = names: rules: !lib.any (n: rules ? ${n}) names;
      noThreshold = rulesOf { config.settings.ingester.wal.disk_full_threshold = 0; };
      noWal = rulesOf { config.settings.ingester.wal.enabled = false; };
      noRetention = rulesOf { config.settings.compactor.retention_enabled = false; };
      noLimit = rulesOf { config.resources.limits.memory = null; };
    in
    (
      allSelect ''namespace="logs",service="loki"'' on
      && on ? LokiDown
      && hasAll disk on
      && on ? LokiRetentionStale
      && on ? LokiMemoryNearLimit
      && noThreshold ? LokiDown
      && hasNone disk noThreshold
      && hasNone disk noWal
      && hasAll disk noRetention
      && !(noRetention ? LokiRetentionStale)
      && !(noLimit ? LokiMemoryNearLimit)
      && rulesOf { prometheus = false; } == null
      && rulesOf { config.metrics.enabled = false; } == null
    )
    || throw "loki alerts: ${builtins.toJSON (builtins.attrNames on)}";

  # A cluster below the minimum Kubernetes version upstream supports is
  # refused with the change record's id. Upstream sets no maximum, so only
  # the lower bound is checked. The meta check is called directly, because a
  # failed meta assertion fails the cluster before its messages can be read.
  loki-k8s-range =
    let
      metaLib = import ../../meta.nix { inherit lib; };
      meta =
        (lokiPackage {
          inherit lib;
          kix = kixlib;
          availability = "none";
          scope = {
            instanceName = "loki";
            namespaceName = "logs";
          };
        }).meta;
      refusals =
        k8sVersion:
        map (a: a.message) (
          builtins.filter (a: !a.assertion) (
            (metaLib.checkMetaStatic {
              packageMeta = meta;
              instanceName = "loki";
              namespaceName = "logs";
              clusterConfig = { inherit k8sVersion; };
              resolvedDepMeta = { };
              resolutionIndex.byKey = { };
            }).assertions
          )
        );
      refused = v: builtins.any (lib.hasInfix "[K0459]") (refusals v);
    in
    (refused "1.24" && refusals "1.25" == [ ] && refusals "1.37.0" == [ ] && refusals null == [ ])
    || throw "loki k8s range: 1.24 ${builtins.toJSON (refusals "1.24")}, 1.25 ${builtins.toJSON (refusals "1.25")}, 1.37.0 ${builtins.toJSON (refusals "1.37.0")}";

  # With a bucket, chunks and index go to the bucket from bucketFrom, the
  # filesystem period stays before it on the claim's directory, and the
  # compactor keeps delete requests and deletion markers in the bucket. The
  # key reaches Loki as two env vars from the key's Secret and appears
  # nowhere in the ConfigMap, and a key change rolls the pod.
  loki-bucket-config =
    let
      ms = manifests (lokiCluster (withBucket { }));
      cfg = lokiConfig ms;
      container = lokiContainer ms;
      envNames = map (e: e.name) container.env;
      keyRef = name: (lib.findFirst (e: e.name == name) null container.env).valueFrom.secretKeyRef;
      cm = (byName "loki-config" (ofKind "ConfigMap" ms)).data."config.yaml";
      annotations = (byName "loki" (ofKind "StatefulSet" ms)).spec.template.metadata.annotations;
    in
    (
      cfg.common.storage == {
        s3 = {
          endpoint = "https://s3.example.net";
          bucketnames = "logs-logs";
          region = "eu-west-1";
          s3forcepathstyle = false;
        };
      }
      &&
        map (p: "${p.from} ${p.object_store}") cfg.schema_config.configs == [
          "2024-04-01 filesystem"
          "2026-01-01 s3"
        ]
      && cfg.storage_config.filesystem.directory == "/var/loki/chunks"
      && cfg.compactor.delete_request_store == "s3"
      && cfg.compactor.deletion_marker_object_store_prefix == "deletion-markers/"
      && cfg.common.path_prefix == "/var/loki"
      &&
        envNames == [
          "AWS_ACCESS_KEY_ID"
          "AWS_SECRET_ACCESS_KEY"
        ]
      &&
        keyRef "AWS_ACCESS_KEY_ID" == {
          name = "logs-bucket-key";
          key = "accessKeyId";
        }
      &&
        keyRef "AWS_SECRET_ACCESS_KEY" == {
          name = "logs-bucket-key";
          key = "secretAccessKey";
        }
      && !lib.hasInfix "not-a-real-secret" cm
      && !lib.hasInfix "GK0123456789" cm
      && annotations ? "checksum/s3-credentials"
    )
    || throw "loki bucket config: ${builtins.toJSON cfg} env ${builtins.toJSON container.env}";

  # A bucketFrom on or before the filesystem period's start drops that
  # period, so a new instance can keep nothing on its claim's chunk
  # directory; without a bucket the config is the filesystem store alone.
  loki-bucket-from-early-date =
    let
      early = lokiConfig (
        manifests (
          lokiCluster (withBucket {
            bucketFrom = "2024-04-01";
          })
        )
      );
      plain = lokiConfig (manifests (lokiCluster { }));
    in
    (
      map (p: "${p.from} ${p.object_store}") early.schema_config.configs == [ "2024-04-01 s3" ]
      && !(early ? storage_config)
      && plain.common.storage ? filesystem
      && !(plain.common.storage ? s3)
      && map (p: p.object_store) plain.schema_config.configs == [ "filesystem" ]
      && plain.compactor.delete_request_store == "filesystem"
      && !(plain.compactor ? deletion_marker_object_store_prefix)
    )
    || throw "loki bucketFrom early: ${builtins.toJSON early.schema_config} plain ${builtins.toJSON plain.common}";

  # A bucket with no bucketFrom is refused, because the build cannot tell
  # a new instance from one with logs on its claim, and so is bucketFrom
  # with no bucket. A malformed date fails the option's type.
  loki-bucket-needs-bucketFrom =
    !lokiFails (withBucket { })
    && lokiFails { bucket = true; }
    && lokiFails { config.bucketFrom = "2026-01-01"; }
    && lokiFails (withBucket {
      bucketFrom = "2026-1-1";
    })
    && !lokiFails { };

  # With a bucket, settings may not move the bucket, write a key inline, or
  # switch to another store, and the matching flags and env vars are
  # refused. Each refusal has a control that changes an unlocked key beside
  # it.
  loki-bucket-locks =
    let
      settings = s: withBucket { settings = s; };
    in
    lokiFails (settings {
      common.storage.s3.endpoint = "https://elsewhere.example.net";
    })
    && lokiFails (settings {
      common.storage.s3.secret_access_key = "inline";
    })
    && lokiFails (settings {
      common.storage.s3.access_key_id = "\${KEY}";
    })
    && lokiFails (settings {
      storage_config.aws.endpoint = "https://elsewhere.example.net";
    })
    && lokiFails (settings {
      storage_config.use_thanos_objstore = true;
    })
    && lokiFails (settings {
      compactor.delete_request_store = "filesystem";
    })
    && lokiFails (settings {
      common.storage = null;
    })
    && !lokiFails (settings {
      common.storage.s3.http_config.idle_conn_timeout = "60s";
    })
    && !lokiFails (settings {
      compactor.compaction_interval = "20m";
    })
    && lokiFails (withBucket {
      extraArgs = [ "-s3.endpoint=elsewhere.example.net" ];
    })
    && lokiFails (withBucket {
      extraArgs = [ "-common.storage.s3.secret-access-key=inline" ];
    })
    && lokiFails (withBucket {
      extraArgs = [ "-use-thanos-objstore=true" ];
    })
    && !lokiFails (withBucket {
      extraArgs = [ "-log.format=json" ];
    })
    && lokiFails (withBucket {
      env.AWS_SECRET_ACCESS_KEY = "inline";
    })
    && lokiFails (withBucket {
      env.AWS_SESSION_TOKEN = "token";
    })
    && !lokiFails (withBucket {
      env.HTTPS_PROXY = "http://proxy.example.net:3128";
    })
    # Without a bucket the S3 flags and settings stay open, as before.
    && !lokiFails { config.extraArgs = [ "-s3.endpoint=elsewhere.example.net" ]; };

  # Restated schema periods must keep the claim before bucketFrom, when
  # there is a filesystem period, and the bucket from it on, with a period
  # starting on bucketFrom. A later s3 period, such as a schema upgrade, is
  # accepted.
  loki-bucket-schema =
    let
      period = from: store: {
        inherit from;
        store = "tsdb";
        object_store = store;
        schema = "v13";
        index = {
          prefix = "index_";
          period = "24h";
        };
      };
      configs = cs: withBucket { settings.schema_config.configs = cs; };
    in
    !lokiFails (configs [
      (period "2024-04-01" "filesystem")
      (period "2026-01-01" "s3")
      (period "2027-01-01" "s3")
    ])
    && lokiFails (configs [
      (period "2024-04-01" "filesystem")
      (period "2026-01-01" "s3")
      (period "2027-01-01" "filesystem")
    ])
    # Without a filesystem period, the periods before bucketFrom are in
    # the bucket (loki-bucket-takeover-schema).
    && !lokiFails (configs [
      (period "2024-04-01" "s3")
      (period "2026-01-01" "s3")
    ])
    && lokiFails (configs [ (period "2024-04-01" "filesystem") ])
    && lokiFails (configs [
      (period "2024-04-01" "filesystem")
      (period "2026-02-01" "s3")
    ])
    # The guard finds the filesystem store's tables by the package's prefix
    # and 24h period; the bucket's periods may use others.
    && lokiFails (configs [
      (lib.recursiveUpdate (period "2024-04-01" "filesystem") { index.prefix = "loki_"; })
      (period "2026-01-01" "s3")
    ])
    && lokiFails (configs [
      (lib.recursiveUpdate (period "2024-04-01" "filesystem") { index.period = "168h"; })
      (period "2026-01-01" "s3")
    ])
    && !lokiFails (configs [
      (period "2024-04-01" "filesystem")
      (lib.recursiveUpdate (period "2026-01-01" "s3") { index.prefix = "loki_"; })
    ])
    && !lokiFails (configs [
      (period "2024-04-01" "filesystem")
      (lib.recursiveUpdate (period "2026-01-01" "s3") { index.period = "168h"; })
    ])
    # A day that does not exist is refused by the option's type.
    && lokiFails (withBucket {
      bucketFrom = "2026-02-30";
    })
    && lokiFails (withBucket {
      bucketFrom = "2026-02-29";
    })
    && !lokiFails (withBucket {
      bucketFrom = "2028-02-29";
    })
    && lokiFails (withBucket {
      bucketFrom = "2100-02-29";
    })
    && !lokiFails (withBucket {
      bucketFrom = "2000-02-29";
    });

  # Two Loki instances with buckets, one per namespace, both build and each
  # reads its own bucket.
  loki-bucket-two-namespaces =
    let
      ms = manifests (mkCluster [
        (
          { ref, ... }:
          {
            instances.logs = lokiInstances ref "logs" (withBucket { });
            instances.audit = lokiInstances ref "audit" (withBucket { });
          }
        )
      ]);
      buckets = map (cm: (builtins.fromJSON cm.data."config.yaml").common.storage.s3.bucketnames) (
        builtins.filter (m: m.metadata.name == "loki-config") (ofKind "ConfigMap" ms)
      );
    in
    lib.sort (a: b: a < b) buckets == [
      "logs-audit"
      "logs-logs"
    ]
    || throw "loki two namespaces: ${builtins.toJSON buckets}";

  # The retention options render Loki's limits. Loki's own minimums are
  # refused at evaluation: a period that is not whole days, a stream period
  # under 24h, and streams with retention off. The old settings keys are
  # refused with the change record's id.
  loki-retention =
    let
      cfg = lokiConfig (
        manifests (lokiCluster {
          config.retention = {
            period = "30d";
            streams = [
              {
                selector = ''{job="k8s-audit"}'';
                period = "8760h";
                priority = 1;
              }
            ];
          };
        })
      );
      plain = lokiConfig (manifests (lokiCluster { }));
    in
    (
      cfg.limits_config.retention_period == "30d"
      &&
        cfg.limits_config.retention_stream == [
          {
            selector = ''{job="k8s-audit"}'';
            period = "8760h";
            priority = 1;
          }
        ]
      && plain.limits_config.retention_period == "168h"
      && !(plain.limits_config ? retention_stream)
      && lokiFails { config.retention.period = "36h"; }
      && !lokiFails { config.retention.period = "0s"; }
      && lokiFails {
        config.retention.streams = [
          {
            selector = ''{level="debug"}'';
            period = "12h";
          }
        ];
      }
      && lokiFails {
        config.retention.streams = [
          {
            selector = "job=audit";
            period = "24h";
          }
        ];
      }
      && lokiFails {
        config = {
          retention.streams = [
            {
              selector = ''{job="k8s-audit"}'';
              period = "8760h";
            }
          ];
          settings.compactor.retention_enabled = false;
        };
      }
      && !lokiFails { config.settings.compactor.retention_enabled = false; }
      && lokiFails { config.settings.limits_config.retention_period = "720h"; }
      && lokiFails { config.settings.limits_config.retention_stream = [ ]; }
      && !lokiFails { config.settings.limits_config.max_query_lookback = "720h"; }
    )
    || throw "loki retention: ${builtins.toJSON cfg.limits_config}";

  # With a bucket, the disk rules say retention frees little of the volume
  # and point at the bucket, and the flush rule names the bucket.
  loki-bucket-alerts =
    let
      rulesWith =
        args:
        alertRulesOf "PrometheusRule" "loki" (
          manifests (mkCluster [
            (
              { ref, ... }:
              {
                instances.logs = lokiInstances ref "logs" args;
                instances.monitoring.prometheus.package = prometheusStub;
              }
            )
          ])
        );
      onBucket = rulesWith (withBucket { });
      onClaim = rulesWith { };
      says =
        rules: alert: text:
        lib.hasInfix text rules.${alert}.annotations.description;
    in
    (
      says onBucket "LokiDiskNearlyFull" "retention frees little"
      && says onBucket "LokiIngestionRefusedDiskFull" "LokiChunkFlushFailing"
      && says onBucket "LokiChunkFlushFailing" "writes to the bucket"
      && says onBucket "LokiRetentionStale" "the logs in the bucket keep growing"
      && says onClaim "LokiDiskNearlyFull" "Shorten retention.period"
      && says onClaim "LokiChunkFlushFailing" "writes to the volume"
    )
    || throw "loki bucket alerts: ${
      builtins.toJSON (lib.mapAttrs (_: r: r.annotations.description) onBucket)
    }";

  # With a bucket, the pod flushes on shutdown with 120 seconds to stop, and
  # the bucket-guard init container checks the claim with bucketFrom
  # before Loki starts. Without one, neither is there.
  loki-bucket-guard-and-shutdown =
    let
      sts = args: byName "loki" (ofKind "StatefulSet" (manifests (lokiCluster args)));
      onBucket = sts (withBucket { });
      plain = sts { };
      guard = builtins.head onBucket.spec.template.spec.initContainers;
      envOf = g: builtins.listToAttrs (map (e: lib.nameValuePair e.name (e.value or null)) g.env);
      guardEnv = envOf guard;
      guardEnvOf =
        args: (envOf (builtins.head (sts args).spec.template.spec.initContainers)).TENANTS_ENABLED;
      cfg = lokiConfig (manifests (lokiCluster (withBucket { })));
      off = lokiConfig (
        manifests (
          lokiCluster (withBucket {
            settings.ingester.wal.flush_on_shutdown = false;
          })
        )
      );
    in
    (
      guard.name == "bucket-guard"
      && guardEnv.BUCKET_FROM == "2026-01-01"
      && guardEnv.MARKER_FILE == "/var/loki/bucket-from"
      && guardEnv.TENANTS_ENABLED == "false"
      && guardEnv.TENANTS_FILE == "/var/loki/tenants-enabled"
      &&
        guardEnvOf (withBucket {
          tenants.enabled = true;
        }) == "true"
      && builtins.any (m: m.mountPath == "/var/loki") guard.volumeMounts
      && onBucket.spec.template.spec.terminationGracePeriodSeconds == 120
      && cfg.ingester.wal.flush_on_shutdown
      && !off.ingester.wal.flush_on_shutdown
      && !(plain.spec.template.spec ? initContainers)
      && plain.spec.template.spec.terminationGracePeriodSeconds == 30
      && !(lokiConfig (manifests (lokiCluster { })) ? ingester)
    )
    || throw "loki guard and shutdown: ${
      builtins.toJSON onBucket.spec.template.spec.initContainers or null
    }";

  # A bucket outside the cluster gets egress to the world on its URL's
  # port. A bucket inside it gets its policy from the edge its URL carries
  # (clusters/test-loki-bucket.nix, with garage-bucket), and one with no
  # edge is refused.
  loki-bucket-outside-egress =
    let
      policy = args: byName "loki-object-storage" (ofKind "CiliumNetworkPolicy" (netpolManifests args));
      https = policy (withBucket { });
      port9000 = policy (withBucket { } // { url = "http://s3.example.net:9000"; });
      # A bucket inside the cluster whose URL carries no edge would get no
      # egress at all where egress is enforced, so it is refused there
      # (K0607), with or without `.svc`; without enforcement it builds.
      onNetpol =
        args:
        evalFails (mkCluster [
          netpolOn
          (
            { ref, ... }:
            {
              instances.logs = lokiInstances ref "logs" args;
            }
          )
        ]);
      inClusterRefused =
        url:
        onNetpol (withBucket { } // { inherit url; }) && !lokiFails (withBucket { } // { inherit url; });
      # netpolOn's stub enforcer renders each intent rule as it is given.
      ports = p: lib.concatMap (r: map (x: x.port) r.ports) p.spec.egress;
    in
    (
      https != null
      && ports https == [ 443 ]
      && builtins.all (r: r.to == "world") https.spec.egress
      && ports port9000 == [ 9000 ]
      && inClusterRefused "http://store.storage.svc.cluster.local:3900"
      && inClusterRefused "http://minio:9000"
      && inClusterRefused "http://store.storage.pod.cluster.local:9000"
      && !onNetpol (withBucket { } // { url = "http://172.18.0.3:3900"; })
      && policy { } == null
    )
    || throw "loki outside egress: ${builtins.toJSON https}";

  # With a bucket, an image.tag older than Loki 3.7.0 is refused: those
  # releases exit at start on the deletion marker prefix the bucket settings
  # set. 3.7.0 and its prerelease build, 3.10.0 (compared by number), a tag
  # that names no version, a build tagged with the Loki version it carries,
  # and an old tag without a bucket all build. An old version with a suffix is refused.
  loki-image-before-3-7 =
    let
      tagged = tag: {
        image = {
          inherit tag;
          digest = null;
        };
      };
      refused = refusalOf (withBucket (tagged "v3.6.23"));
    in
    (
      lokiFails (withBucket (tagged "3.6.23"))
      && lokiFails (withBucket (tagged "2.9.4"))
      && !lokiFails (withBucket (tagged "3.7.0"))
      && !lokiFails (withBucket (tagged "3.7.0-rc.1"))
      && !lokiFails (withBucket (tagged "main-1a2b3c4"))
      && !lokiFails (withBucket (tagged "3.10.0"))
      && !lokiFails (withBucket (tagged "latest"))
      && lokiFails (withBucket (tagged "3.6.23-amd64"))
      && !lokiFails (withBucket (tagged "3.7.11-own-build"))
      && !lokiFails (withBucket { })
      && !lokiFails { config = tagged "3.6.23"; }
      && refused.option == "image.tag"
      && lib.hasInfix "compactor.deletion_marker_object_store_prefix" refused.message
      && lib.hasInfix "3.7.0 or later" refused.fix
      && lib.hasInfix "names a version before 3.7.0" refused.message
      && lib.hasInfix "the Loki version it was built from" refused.fix
    )
    || throw "loki image before 3.7: ${builtins.toJSON refused}";

  # Refusals read through their text: K8214 for the old retention keys, and
  # a key in settings pointing at the dependency's credentials.
  loki-refusal-texts =
    let
      oldRetention = refusalOf { config.settings.limits_config.retention_period = "720h"; };
      inlineKey = refusalOf (withBucket {
        settings.common.storage.s3.secret_access_key = "inline";
      });
      # A null block sets no key, so the address of the bucket refuses it.
      nullBlock = refusalOf (withBucket {
        settings.common.storage.s3 = null;
      });
      inlineAddress = refusalOf (withBucket {
        settings.common.storage.s3.endpoint = "https://x.example.net";
      });
    in
    (
      (refusalOf { config.settings.ingester.wal.dir = "/tmp/wal"; }).id == "K1417"
      && (flagRefusalOf { config.extraArgs = [ "-store.retention=1h" ]; }).id == "K1417"
      &&
        (flagRefusalOf { config.extraArgs = [ "-common.storage.object-store.backend=s3" ]; }).id == "K1417"
      && !((flagRefusalOf { config.extraArgs = [ "-auth.enabled=true" ]; }) ? id)
      && oldRetention.id == "K8214"
      && lib.hasInfix "limits_config.retention_period" oldRetention.message
      && lib.hasInfix "retention.period" oldRetention.fix
      && lib.hasInfix "credentials" inlineKey.fix
      && lib.hasInfix "AWS_SECRET_ACCESS_KEY" inlineKey.message
      && lib.hasInfix "come from deps.s3Bucket" nullBlock.message
      && !(lib.hasInfix "credentials" nullBlock.message)
      && lib.hasInfix "deps.s3Bucket" inlineAddress.fix
    )
    || throw "loki refusal texts: ${
      builtins.toJSON [
        oldRetention
        inlineKey
        inlineAddress
      ]
    }";

  # The rest of the locks: the storage blocks Loki applies last, the data
  # paths that could move to /tmp, the bucket's own blocks, and the flags
  # for each. Each beside a control that runs.
  loki-more-locks =
    let
      settings = s: withBucket { settings = s; };
      plainSettings = s: { config.settings = s; };
      flag = f: withBucket { extraArgs = [ f ]; };
    in
    lokiFails (plainSettings {
      common.storage.congestion_control.enabled = true;
    })
    && lokiFails (plainSettings {
      common.storage.object_store.backend = "s3";
    })
    && lokiFails (plainSettings {
      ingester.wal.dir = "/tmp/wal";
    })
    && lokiFails (plainSettings {
      storage_config.tsdb_shipper.active_index_directory = "/tmp/i";
    })
    && lokiFails (plainSettings {
      compactor.working_directory = "/tmp/c";
    })
    && !lokiFails (plainSettings {
      ingester.wal.checkpoint_duration = "10m";
    })
    && !lokiFails (plainSettings {
      compactor.retention_enabled = null;
    })
    && lokiFails (settings {
      storage_config.filesystem.directory = "/tmp/chunks";
    })
    && lokiFails (settings {
      compactor.deletion_marker_object_store_prefix = "elsewhere/";
    })
    && lokiFails (settings {
      common.storage.s3.s3 = "s3://key:secret@host/bucket";
    })
    && lokiFails (flag "-object-store.backend=filesystem")
    && lokiFails (flag "-local.chunk-directory=/tmp")
    && lokiFails (flag "-compactor.delete-request-store=filesystem")
    && lokiFails (flag "-common.storage.congestion-control.enabled=true")
    && lokiFails { config.extraArgs = [ "-common.storage.object-store.backend=s3" ]; }
    && lokiFails { config.extraArgs = [ "-store.retention=1h" ]; }
    && lokiFails { config.extraArgs = [ "-compactor.retention-enabled=false" ]; }
    && lokiFails { config.extraArgs = [ "-schema-config-file=/tmp/s.yaml" ]; }
    && lokiFails { config.extraArgs = [ "-ingester.wal-dir=/tmp/wal" ]; }
    && !lokiFails (flag "-log.level=debug")
    && lokiFails (withBucket {
      env.AWS_PROFILE = "other";
    })
    && lokiFails (withBucket {
      env.AWS_SHARED_CREDENTIALS_FILE = "/tmp/c";
    })
    && !lokiFails { config.env.AWS_PROFILE = "other"; }
    && lokiFails (withBucket {
      bucketFrom = "2026-13-45";
    })
    && lokiFails {
      config.retention.streams = [
        {
          selector = ''{job="k8s-audit"}'';
          period = "36h";
        }
      ];
    };

  # A bucket whose provider reports an expiry is refused (K1846): it would
  # delete Loki's index and cluster seed. No expiry (null), and a provider
  # that does not say (the field left out), are accepted.
  loki-bucket-expiry =
    let
      withExpiry = days: withBucket { } // { expireAfterDays = days; };
    in
    lokiFails (withExpiry 30)
    && lokiFails (withExpiry 3650)
    && !lokiFails (withExpiry null)
    && !lokiFails (withBucket { })
    && !lokiFails { };

  # A key that may not read or write the bucket is refused (K4119): Loki
  # reads and writes chunks and its index, and the compactor deletes them.
  # A writer's rights, and a provider that does not say, are accepted.
  loki-bucket-permissions =
    let
      withRights = permissions: withBucket { } // { inherit permissions; };
    in
    lokiFails (withRights {
      read = true;
      write = false;
      owner = false;
    })
    && lokiFails (withRights {
      read = false;
      write = true;
    })
    && !lokiFails (withRights {
      read = true;
      write = true;
      owner = false;
    })
    && !lokiFails (withRights {
      owner = false;
    })
    && !lokiFails (withBucket { });
  # tenants.enabled sets auth_enabled, which settings and the flag may not
  # change, and the instance publishes it on `out.tenants`. Without it,
  # auth stays off and the rendered config is as before.
  loki-tenants-auth =
    let
      on = lokiConfig (
        manifests (lokiCluster {
          config.tenants.enabled = true;
        })
      );
      off = lokiConfig (manifests (lokiCluster { }));
      outOf = args: (lokiCluster args).instances.logs.loki.out;
      refused = refusalOf { config.settings.auth_enabled = true; };
    in
    (
      on.auth_enabled
      && !off.auth_enabled
      && !(off ? runtime_config)
      && !(off ? ruler)
      &&
        (outOf { config.tenants.enabled = true; }).tenants == {
          enabled = true;
          multiTenantQueries = false;
        }
      &&
        (outOf { config.settings.querier.multi_tenant_queries_enabled = true; }).tenants == {
          enabled = false;
          multiTenantQueries = true;
        }
      && (outOf { }).pushUrl == (outOf { }).serviceUrl
      && lokiFails { config.settings.auth_enabled = true; }
      && lokiFails { config.extraArgs = [ "-auth.enabled=true" ]; }
      && lokiFails { config.settings.querier.multi_tenant_queries_enabled = "yes"; }
      && !lokiFails { config.settings.querier.multi_tenant_queries_enabled = false; }
      && lib.hasInfix "tenants.enabled" (builtins.toJSON refused)
    )
    || throw "loki tenants auth: on ${builtins.toJSON on.auth_enabled} refusal ${builtins.toJSON refused}";

  # tenants.overrides renders Loki's runtime config file, mounted beside
  # config.yaml and named by runtime_config.file, with no checksum on the
  # pod template. Without overrides there is no file and no mount.
  loki-tenants-overrides =
    let
      ms = manifests (lokiCluster {
        config.tenants = {
          enabled = true;
          overrides = {
            team-a.retention = {
              period = "720h";
              streams = [
                {
                  selector = ''{job="audit"}'';
                  period = "8760h";
                }
              ];
            };
            team-b.limits.ingestion_rate_mb = 8;
            team-c.retention.period = "0s";
          };
        };
      });
      cfg = lokiConfig ms;
      pod = lokiPod ms;
      mounts = (builtins.head pod.spec.containers).volumeMounts;
      plain = manifests (lokiCluster { });
    in
    (
      cfg.runtime_config.file == "/etc/loki-runtime/runtime.yaml"
      &&
        runtimeOf ms == {
          overrides = {
            team-a = {
              retention_period = "720h";
              retention_stream = [
                {
                  selector = ''{job="audit"}'';
                  period = "8760h";
                  priority = 0;
                }
              ];
            };
            team-b.ingestion_rate_mb = 8;
            team-c.retention_period = "0s";
          };
        }
      && builtins.any (m: m.mountPath == "/etc/loki-runtime") mounts
      && builtins.attrNames pod.metadata.annotations == [ "checksum/config" ]
      && runtimeOf plain == null
      && !(builtins.any (m: m.mountPath == "/etc/loki-runtime")
        (builtins.head (lokiPod plain).spec.containers).volumeMounts
      )
    )
    || throw "loki tenants overrides: ${builtins.toJSON (runtimeOf ms)} annotations ${builtins.toJSON pod.metadata.annotations}";

  # The overrides' retention gets the whole-day checks the instance's gets,
  # retention keys in `limits` are refused, a tenant ID Loki refuses is
  # refused, and without tenants only `fake` may be named. Each beside a
  # control that builds.
  loki-tenants-overrides-checks =
    let
      with' = enabled: overrides: { config.tenants = { inherit enabled overrides; }; };
      refusedPeriod = refusalOf (with' true { team-a.retention.period = "36h"; });
    in
    (
      lokiFails (with' true { team-a.retention.period = "36h"; })
      && !lokiFails (with' true { team-a.retention.period = "48h"; })
      && lokiFails (
        with' true {
          team-a.retention.streams = [
            {
              selector = ''{job="x"}'';
              period = "12h";
            }
          ];
        }
      )
      && lokiFails (with' true { team-a.limits.retention_period = "720h"; })
      && lokiFails (with' true { team-a.limits.retention_stream = [ ]; })
      && !lokiFails (with' true { team-a.limits.max_query_lookback = "720h"; })
      && lokiFails (with' true { "a|b".limits.ingestion_rate_mb = 1; })
      && lokiFails (with' true { "..".limits.ingestion_rate_mb = 1; })
      && !lokiFails (with' true { "Team_A.(x)".limits.ingestion_rate_mb = 1; })
      && lokiFails (with' false { team-a.limits.ingestion_rate_mb = 1; })
      && !lokiFails (with' false { fake.limits.ingestion_rate_mb = 1; })
      && lokiFails (
        (with' true {
          team-a.retention.streams = [
            {
              selector = ''{job="x"}'';
              period = "48h";
            }
          ];
        })
        // {
          config =
            (with' true {
              team-a.retention.streams = [
                {
                  selector = ''{job="x"}'';
                  period = "48h";
                }
              ];
            }).config
            // {
              settings.compactor.retention_enabled = false;
            };
        }
      )
      && lokiFails ({
        config = (with' true { team-a.limits.ingestion_rate_mb = 1; }).config // {
          settings.runtime_config.file = "/tmp/other.yaml";
        };
      })
      && !lokiFails { config.settings.runtime_config.file = "/tmp/other.yaml"; }
      && lokiFails ({
        config = (with' true { team-a.limits.ingestion_rate_mb = 1; }).config // {
          extraArgs = [ "-runtime-config.file=/tmp/other.yaml" ];
        };
      })
      && refusedPeriod.option == ''tenants.overrides."team-a".retention.period''
    )
    || throw "loki tenants overrides checks: ${builtins.toJSON refusedPeriod}";

  # Rules render one ConfigMap per tenant, mounted under the ruler's local
  # rule directory, and the ruler reads them from local files, with its
  # rule copies and write-ahead log on the claim. The same holds with a
  # bucket, where Loki would otherwise read rules from the bucket. Alerts go
  # to the alertmanager dependency's pods by SRV name, and recording rules
  # to the prometheusServer dependency's remote-write URL.
  loki-rules-config =
    let
      args = {
        config = {
          tenants.enabled = true;
          rules =
            rulesFor
              [
                "team-a"
                "team-b"
              ]
              [ alertRule recordRule ];
        };
        extra = alertmanagerStub amOut // remoteWriteStub rwOut;
      };
      ms = manifests (lokiCluster args);
      cfg = lokiConfig ms;
      pod = lokiPod ms;
      mounts = (builtins.head pod.spec.containers).volumeMounts;
      cmA = byName "loki-rules-team-a" (ofKind "ConfigMap" ms);
      onBucket = lokiConfig (
        manifests (
          lokiCluster (
            withBucket { rules = rulesFor [ "fake" ] [ alertRule ]; }
            // {
              extra = alertmanagerStub amOut;
            }
          )
        )
      );
    in
    (
      cfg.ruler.storage == {
        type = "local";
        local.directory = "/etc/loki-rules";
      }
      && cfg.ruler.rule_path == "/var/loki/rules-temp"
      && cfg.ruler.wal.dir == "/var/loki/ruler-wal"
      && cfg.ruler.enable_alertmanager_discovery
      && cfg.ruler.alertmanager_url == "http://_web._tcp.alertmanager.logs.svc.cluster.local/"
      &&
        cfg.ruler.remote_write == {
          enabled = true;
          clients.prometheusServer.url = rwOut.remoteWriteUrl;
        }
      &&
        builtins.fromJSON cmA.data.shop == {
          groups = [
            {
              name = "shop";
              rules = [
                {
                  inherit (alertRule)
                    alert
                    expr
                    "for"
                    labels
                    annotations
                    ;
                }
                { inherit (recordRule) record expr; }
              ];
            }
          ];
        }
      && byName "loki-rules-team-b" (ofKind "ConfigMap" ms) != null
      && builtins.any (m: m.mountPath == "/etc/loki-rules/team-a") mounts
      && builtins.any (m: m.mountPath == "/etc/loki-rules/team-b") mounts
      && builtins.attrNames pod.metadata.annotations == [ "checksum/config" ]
      && onBucket.ruler.storage.type == "local"
      && !(onBucket.ruler ? remote_write)
    )
    || throw "loki rules config: ${builtins.toJSON cfg.ruler}";

  # A dependency alone turns nothing on: without rules, an alertmanager and
  # a remote-write store in the namespace leave the config as it was, and
  # an alert-only rule set leaves remote write off.
  loki-rules-dependencies-alone =
    let
      plain = lokiConfig (manifests (lokiCluster { }));
      withDeps = lokiConfig (
        manifests (lokiCluster {
          extra = alertmanagerStub amOut // remoteWriteStub rwOut;
        })
      );
      alertsOnly = lokiConfig (
        manifests (lokiCluster {
          config.rules = rulesFor [ "fake" ] [ alertRule ];
          extra = alertmanagerStub amOut // remoteWriteStub rwOut;
        })
      );
      recordsOnly = lokiConfig (
        manifests (lokiCluster {
          config.rules = rulesFor [ "fake" ] [ recordRule ];
          extra = alertmanagerStub amOut // remoteWriteStub rwOut;
        })
      );
    in
    (
      plain == withDeps
      && !(alertsOnly.ruler ? remote_write)
      && alertsOnly.ruler ? alertmanager_url
      && !(recordsOnly.ruler ? alertmanager_url)
      && recordsOnly.ruler.remote_write.enabled
    )
    || throw "loki rules dependencies alone: ${builtins.toJSON alertsOnly.ruler}";

  # An alerting rule needs somewhere to send, and a recording rule a
  # remote-write target: the bound provider's out.remoteWriteUrl, or a
  # client in settings. A prometheusServer without the URL is refused only
  # with a recording rule. Each refusal sits beside a control that builds.
  loki-rules-targets =
    let
      rules = rs: { config.rules = rulesFor [ "fake" ] rs; };
      noUrl = remoteWriteStub { serviceUrl = "http://prometheus.example.net:9090"; };
    in
    lokiFails (rules [ alertRule ])
    && !lokiFails (
      rules [ alertRule ]
      // {
        config.rules = rulesFor [ "fake" ] [ alertRule ];
        config.settings.ruler.alertmanager_url = "http://alertmanager.example.net:9093";
      }
    )
    && !lokiFails (rules [ alertRule ] // { extra = alertmanagerStub amOut; })
    # A provider with only a URL gets the alerts there, without discovery.
    && (
      (lokiConfig (
        manifests (
          lokiCluster (
            rules [ alertRule ]
            // {
              extra = alertmanagerStub { serviceUrl = "http://am.example.net:9093"; };
            }
          )
        )
      )).ruler == {
        storage = {
          type = "local";
          local.directory = "/etc/loki-rules";
        };
        rule_path = "/var/loki/rules-temp";
        wal.dir = "/var/loki/ruler-wal";
        enable_alertmanager_discovery = false;
        alertmanager_url = "http://am.example.net:9093";
      }
    )
    && lokiFails (rules [ alertRule ] // { extra = alertmanagerStub { namespace = "logs"; }; })
    && lokiFails (rules [ recordRule ])
    && lokiFails (rules [ recordRule ] // { extra = noUrl; })
    && !lokiFails (rules [ alertRule ] // { extra = noUrl // alertmanagerStub amOut; })
    && !lokiFails (rules [ recordRule ] // { extra = remoteWriteStub rwOut; })
    && !lokiFails {
      config = {
        rules = rulesFor [ "fake" ] [ recordRule ];
        settings.ruler.remote_write.clients.store.url = "http://store.example.net/api/v1/write";
      };
    };

  # The build checks each rule file's shape: one of alert and record per
  # rule, no `for` or annotations on a recording rule, unique group names,
  # usable file names, tenant IDs that can name a ConfigMap, and only
  # `fake` without tenants. Each beside a control.
  loki-rules-shape =
    let
      withAm = config: {
        inherit config;
        extra = alertmanagerStub amOut // remoteWriteStub rwOut;
      };
      one = rs: withAm { rules = rulesFor [ "fake" ] rs; };
      groups = gs: withAm { rules.fake.shop.groups = gs; };
      group = name: {
        inherit name;
        rules = [ alertRule ];
      };
      tenants =
        enabled: ts:
        withAm {
          tenants.enabled = enabled;
          rules = rulesFor ts [ alertRule ];
        };
    in
    !lokiFails (one [
      alertRule
      recordRule
    ])
    && lokiFails (one [ (alertRule // { record = "x"; }) ])
    && lokiFails (one [ { expr = "vector(1)"; } ])
    && lokiFails (one [ (recordRule // { "for" = "5m"; }) ])
    && lokiFails (one [ (recordRule // { annotations.summary = "x"; }) ])
    && lokiFails (one [ (alertRule // { "for" = "five minutes"; }) ])
    # Loki refuses these names, and one refused file stops every reload.
    && lokiFails (one [ (recordRule // { record = "shop-errors"; }) ])
    && lokiFails (one [ (recordRule // { labels."team-name" = "a"; }) ])
    && lokiFails (one [ (alertRule // { annotations."run-book" = "a"; }) ])
    && !lokiFails (one [
      (recordRule // { labels.team_name = "a"; })
      (
        alertRule
        // {
          alert = "Shop errors";
          annotations.run_book = "a";
        }
      )
    ])
    && lokiFails (groups [
      (group "a")
      (group "a")
    ])
    && !lokiFails (groups [
      (group "a")
      (group "b")
    ])
    && lokiFails (withAm {
      rules.fake."..hidden".groups = [ (group "a") ];
    })
    && !lokiFails (withAm {
      rules.fake."shop.rules".groups = [ (group "a") ];
    })
    && lokiFails (tenants false [ "team-a" ])
    && !lokiFails (tenants false [ "fake" ])
    && !lokiFails (
      tenants true [
        "team-a"
        "fake"
      ]
    )
    && lokiFails (tenants true [ "Team_A" ])
    && lokiFails (tenants true [ (lib.concatStrings (lib.replicate 58 "a")) ])
    && !lokiFails (tenants true [ (lib.concatStrings (lib.replicate 57 "a")) ]);

  # With rules, the ruler's store, its paths, the switch to the Thanos
  # client that would make it read another store, and the keys set from a
  # dependency are locked, in settings and as flags. Without rules they
  # stay open.
  loki-rules-locks =
    let
      on = config: {
        config = {
          rules = rulesFor [ "fake" ] [ alertRule recordRule ];
        }
        // config;
        extra = alertmanagerStub amOut // remoteWriteStub rwOut;
      };
    in
    lokiFails (on {
      settings.ruler.storage.type = "s3";
    })
    && lokiFails (on {
      settings.ruler.rule_path = "/tmp/rules";
    })
    && lokiFails (on {
      settings.ruler.wal.dir = "/tmp/wal";
    })
    && lokiFails (on {
      settings.storage_config.use_thanos_objstore = true;
    })
    && lokiFails (on {
      settings.ruler.alertmanager_url = "http://elsewhere:9093";
    })
    && lokiFails (on {
      settings.ruler.remote_write.clients.prometheusServer.url = "http://x";
    })
    && !lokiFails (on {
      settings.ruler.remote_write.clients.other.url = "http://x";
    })
    && !lokiFails (on {
      settings.ruler.evaluation_interval = "30s";
    })
    && lokiFails (on {
      extraArgs = [ "-ruler.storage.type=s3" ];
    })
    && lokiFails (on {
      extraArgs = [ "-ruler.wal.dir=/tmp" ];
    })
    && lokiFails (on {
      extraArgs = [ "-use-thanos-objstore=true" ];
    })
    && !lokiFails (on {
      extraArgs = [ "-ruler.evaluation-interval=30s" ];
    })
    && lokiFails (on {
      extraArgs = [ "-ruler.alertmanager-url=http://elsewhere:9093" ];
    })
    && lokiFails (on {
      extraArgs = [ "-ruler.remote-write.enabled=false" ];
    })
    # The alerting and remote-write flags follow the same conditions as
    # their settings: open without an alerting or a recording rule.
    && !lokiFails {
      config = {
        rules = rulesFor [ "fake" ] [ recordRule ];
        extraArgs = [ "-ruler.alertmanager-url=http://elsewhere:9093" ];
      };
      extra = remoteWriteStub rwOut;
    }
    && !lokiFails {
      config = {
        rules = rulesFor [ "fake" ] [ alertRule ];
        extraArgs = [ "-ruler.remote-write.enabled=false" ];
      };
      extra = alertmanagerStub amOut;
    }
    && !lokiFails { config.settings.ruler.storage.type = "local"; }
    && !lokiFails { config.extraArgs = [ "-ruler.wal.dir=/tmp" ]; };

  # Two instances with tenants and rules, one per namespace, keep their
  # ConfigMaps apart.
  loki-rules-two-namespaces =
    let
      instances =
        ref: ns:
        lokiInstances ref ns {
          config = {
            tenants = {
              enabled = true;
              overrides.team-a.limits.ingestion_rate_mb = 4;
            };
            rules = rulesFor [ "team-a" ] [ alertRule ];
          };
          extra = alertmanagerStub (amOut // { fqdn = "alertmanager.${ns}.svc.cluster.local"; });
        };
      ms = manifests (mkCluster [
        (
          { ref, ... }:
          {
            instances.logs = instances ref "logs";
            instances.audit = instances ref "audit";
          }
        )
      ]);
      named =
        n:
        map (m: m.metadata.namespace) (builtins.filter (m: m.metadata.name == n) (ofKind "ConfigMap" ms));
    in
    (
      lib.sort (a: b: a < b) (named "loki-rules-team-a") == [
        "audit"
        "logs"
      ]
      &&
        lib.sort (a: b: a < b) (named "loki-runtime") == [
          "audit"
          "logs"
        ]
    )
    || throw "loki rules two namespaces: ${builtins.toJSON (named "loki-rules-team-a")}";

  # With tenants on, the health check names a tenant, which Loki requires
  # on every request. Without them it sends none.
  loki-health-check-tenant =
    let
      envOf =
        config:
        let
          job = builtins.head (
            builtins.filter (j: lib.hasPrefix "loki-" j.metadata.name) (
              ofKind "Job" (
                manifests (lokiCluster {
                  config = config // {
                    healthCheck.enabled = true;
                  };
                })
              )
            )
          );
        in
        map (e: e.name) (builtins.head job.spec.template.spec.containers).env;
    in
    (
      builtins.elem "LOKI_TENANT" (envOf {
        tenants.enabled = true;
      })
      && !(builtins.elem "LOKI_TENANT" (envOf { }))
      && builtins.elem "LOKI_URL" (envOf { })
    )
    || throw "loki health check tenant: ${
      builtins.toJSON (envOf {
        tenants.enabled = true;
      })
    }";

  # With several replicas the health check asks each pod for its ring,
  # through the headless Service and the replica count. One replica keeps
  # the probe as it was, so its Job is unchanged.
  loki-health-check-ring =
    let
      envOf =
        args:
        let
          job = builtins.head (
            builtins.filter (j: lib.hasPrefix "loki-" j.metadata.name) (
              ofKind "Job" (
                manifests (
                  lokiCluster (
                    args
                    // {
                      config = (args.config or { }) // {
                        healthCheck.enabled = true;
                      };
                    }
                  )
                )
              )
            )
          );
        in
        builtins.listToAttrs (
          map (e: {
            inherit (e) name;
            value = e.value or null;
          }) (builtins.head job.spec.template.spec.containers).env
        );
      several = envOf (replicatedWith { });
      one = envOf (withBucket { });
    in
    (
      several.LOKI_REPLICAS == "3"
      && lib.hasPrefix "http://loki-headless.logs.svc." several.LOKI_PODS_URL
      && lib.hasSuffix ":3100" several.LOKI_PODS_URL
      && !(one ? LOKI_REPLICAS)
      && !(one ? LOKI_PODS_URL)
    )
    || throw "loki health check ring: ${builtins.toJSON { inherit several one; }}";

  # A bucket another Loki wrote: with no filesystem period, TSDB periods in
  # the bucket may come before bucketFrom, and only filesystem periods must
  # keep the package's index prefix and period. BoltDB periods and
  # filesystem periods before bucketFrom beside bucket ones stay refused.
  # Retention "0s" keeps everything.
  loki-bucket-takeover-schema =
    let
      period = from: store: prefix: {
        inherit from;
        store = "tsdb";
        object_store = store;
        schema = "v13";
        index = {
          inherit prefix;
          period = "24h";
        };
      };
      configs =
        from: cs:
        withBucket {
          bucketFrom = from;
          settings.schema_config.configs = cs;
          retention.period = "0s";
          tenants.enabled = true;
        };
      helmPeriod = period "2024-04-01" "s3" "loki_index_";
      takeover = manifests (lokiCluster (configs "2024-04-01" [ helmPeriod ]));
      rendered = lokiConfig takeover;
      # The bucket-guard init container learns that the schema has no
      # filesystem period, and then refuses a claim with filesystem logs.
      guardEnv = ms: map (e: e.name) (builtins.head (lokiPod ms).spec.initContainers).env;
    in
    (
      !lokiFails (configs "2024-04-01" [ helmPeriod ])
      && builtins.elem "NO_FILESYSTEM_PERIOD" (guardEnv takeover)
      && !builtins.elem "NO_FILESYSTEM_PERIOD" (guardEnv (manifests (lokiCluster (withBucket { }))))
      && rendered.schema_config.configs == [ helmPeriod ]
      && rendered.limits_config.retention_period == "0s"
      && rendered.compactor.retention_enabled
      && !lokiFails (
        configs "2025-01-01" [
          (period "2023-01-01" "s3" "loki_index_")
          (period "2025-01-01" "s3" "index_")
        ]
      )
      && lokiFails (
        configs "2025-01-01" [
          ((period "2023-01-01" "s3" "loki_index_") // { store = "boltdb-shipper"; })
          (period "2025-01-01" "s3" "index_")
        ]
      )
      # A BoltDB period in the bucket is refused at bucketFrom too, which
      # is where the takeover's periods start.
      &&
        (refusalOf (configs "2024-04-01" [ (helmPeriod // { store = "boltdb-shipper"; }) ])).id or null
        == "K5155"
      && lokiFails (
        configs "2025-01-01" [
          (period "2023-01-01" "s3" "loki_index_")
          (period "2024-04-01" "filesystem" "index_")
          (period "2025-01-01" "s3" "index_")
        ]
      )
      && lokiFails (
        configs "2025-01-01" [
          (period "2024-04-01" "filesystem" "loki_index_")
          (period "2025-01-01" "s3" "index_")
        ]
      )
      && !lokiFails (
        configs "2025-01-01" [
          (period "2024-04-01" "filesystem" "index_")
          (period "2025-01-01" "s3" "loki_index_")
        ]
      )
    )
    || throw "loki bucket takeover schema: ${builtins.toJSON rendered.schema_config}";

  # The ruler's alerts render only with rules: evaluation failures with any
  # rule, the missing Alertmanager when the ruler sends alerts, and the
  # remote-write lag with recording rules.
  loki-ruler-alerts =
    let
      rulesWith =
        rs:
        alertRulesOf "PrometheusRule" "loki" (
          manifests (mkCluster [
            (
              { ref, ... }:
              {
                instances.logs = lokiInstances ref "logs" {
                  config.rules = rulesFor [ "fake" ] rs;
                  extra = alertmanagerStub amOut // remoteWriteStub rwOut;
                };
                instances.monitoring.prometheus.package = prometheusStub;
              }
            )
          ])
        );
      ruler = [
        "LokiRuleEvaluationFailing"
        "LokiRulerNoAlertmanager"
        "LokiRulerRemoteWriteBehind"
      ];
      has = rules: builtins.filter (n: rules ? ${n}) ruler;
      plain = rulesOf { };
      both = rulesWith [
        alertRule
        recordRule
      ];
    in
    (
      has plain == [ ]
      && has both == ruler
      && allSelect ''namespace="logs",service="loki"'' both
      &&
        has (rulesWith [ alertRule ]) == [
          "LokiRuleEvaluationFailing"
          "LokiRulerNoAlertmanager"
        ]
      &&
        has (rulesWith [ recordRule ]) == [
          "LokiRuleEvaluationFailing"
          "LokiRulerRemoteWriteBehind"
        ]
    )
    || throw "loki ruler alerts: ${builtins.toJSON (has both)}";

  # With a bucket above `none`, three pods share a memberlist ring found
  # through the headless Service, each registering its own IP, and each
  # runs on a claim of its own, of the class the storageClasses dependency
  # names. Rule groups are shared among the pods, and the delete API is
  # off. At `none` the same instance keeps one pod on the storage claim and
  # the in-memory ring.
  loki-replicas-config =
    let
      ms = manifests (
        lokiCluster (
          replicatedWith { storage.size = "3Gi"; }
          // {
            storageClasses = true;
          }
        )
      );
      cfg = lokiConfig ms;
      sts = byName "loki" (ofKind "StatefulSet" ms);
      headless = byName "loki-headless" (ofKind "Service" ms);
      podIp = lib.findFirst (e: e.name == "POD_IP") null (lokiContainer ms).env;
      claim = builtins.head sts.spec.volumeClaimTemplates;
      guard = builtins.head sts.spec.template.spec.initContainers;
      one = manifests (
        lokiCluster (
          replicatedWith { }
          // {
            replicated = false;
            availability = "none";
          }
        )
      );
      oneCfg = lokiConfig one;
      oneSts = byName "loki" (ofKind "StatefulSet" one);
      unnamed =
        builtins.head
          (byName "loki" (ofKind "StatefulSet" (manifests (lokiCluster (replicatedWith { })))))
          .spec.volumeClaimTemplates;
    in
    (
      sts.spec.replicas == 3
      && cfg.common.replication_factor == 3
      && cfg.common.instance_addr == "\${POD_IP}"
      && cfg.common.ring.kvstore.store == "memberlist"
      && cfg.memberlist.join_members == [ "dns+loki-headless.logs.svc.cluster.local:7946" ]
      && cfg.memberlist.bind_port == 7946
      && cfg.memberlist.cluster_label == "logs/loki"
      && cfg.memberlist.rejoin_interval == "1m"
      && cfg.ruler.enable_sharding
      && cfg.limits_config.deletion_mode == "disabled"
      && cfg.ingester.wal.flush_on_shutdown
      && podIp.valueFrom.fieldRef.fieldPath == "status.podIP"
      && headless.spec.publishNotReadyAddresses
      && claim.metadata.name == "data"
      && claim.spec.resources.requests.storage == "3Gi"
      && claim.spec.storageClassName == "standard"
      && !(unnamed.spec ? storageClassName)
      && builtins.elem {
        name = "data";
        mountPath = "/var/loki";
      } (lokiContainer ms).volumeMounts
      && builtins.elem {
        name = "data";
        mountPath = "/var/loki";
      } guard.volumeMounts
      && lib.findFirst (e: e.name == "NO_FILESYSTEM_PERIOD") null guard.env != null
      && !(builtins.any (v: v.name == "data") sts.spec.template.spec.volumes)
      && byName "loki" (ofKind "PodDisruptionBudget" ms) != null
      && oneSts.spec.replicas == 1
      && !(oneSts.spec ? volumeClaimTemplates)
      && builtins.any (v: v.name == "data" && v ? persistentVolumeClaim) oneSts.spec.template.spec.volumes
      && oneCfg.common.ring.kvstore.store == "inmemory"
      && oneCfg.common.instance_addr == "127.0.0.1"
      && oneCfg.common.replication_factor == 1
      && !(oneCfg ? memberlist)
      && !(oneCfg.limits_config ? deletion_mode)
      && !(oneCfg ? ruler)
      && byName "loki" (ofKind "PodDisruptionBudget" one) == null
    )
    || throw "loki replicas config: ${
      builtins.toJSON {
        inherit (sts.spec) replicas;
        inherit claim;
        memberlist = cfg.memberlist or null;
      }
    }";

  # Without a bucket the instance stays at one replica whatever the level,
  # under a ceiling on the StatefulSet. With a bucket it runs three at
  # every level above `none`.
  loki-replicas-levels =
    let
      replicasAt =
        args: level:
        (byName "loki" (ofKind "StatefulSet" (manifests (lokiCluster (args // { availability = level; })))))
        .spec.replicas;
      # `zone` needs zones; loki-replicas-zones covers it.
      levels = [
        "pod"
        "node"
      ];
    in
    (
      builtins.all (l: replicasAt { } l == 1) ([ "none" ] ++ levels)
      && builtins.all (l: replicasAt (replicatedWith { }) l == 3) levels
    )
    || throw "loki replicas levels: ${
      builtins.toJSON (
        map (l: [
          l
          (replicasAt { } l)
        ]) levels
      )
    }";

  # Several replicas refuse a storage dependency, which one pod at a time
  # can mount, and a filesystem schema period, whose logs are on one claim.
  # One replica refuses a missing storage dependency. Each refusal sits
  # beside the same instance without the refused value.
  loki-replicas-volume-refusals =
    let
      fs = {
        from = "2023-01-01";
        store = "tsdb";
        object_store = "filesystem";
        schema = "v13";
        index = {
          prefix = "index_";
          period = "24h";
        };
      };
      checks = {
        # The `storage` claim beside an instance that runs three pods.
        storageBoundRefused = lokiFails (
          replicatedWith { }
          // {
            replicated = false;
            availability = "node";
          }
        );
        control = !lokiFails (replicatedWith { });
        packagePeriodRefused = lokiFails (replicatedWith {
          bucketFrom = "2026-01-01";
        });
        settingsPeriodRefused = lokiFails (replicatedWith {
          settings.schema_config.configs = [
            fs
            (
              fs
              // {
                from = "2024-01-01";
                object_store = "s3";
              }
            )
          ];
        });
        periodOneReplica =
          !lokiFails (
            replicatedWith { bucketFrom = "2026-01-01"; }
            // {
              replicated = false;
              availability = "none";
            }
          );
        # Another workload's claim that answers `storage` binds to Loki too.
        foreignClaimRefused = lokiFails (
          replicatedWith { }
          // {
            extra.grafana-data = {
              package = pvcPackage;
              aliases = [ "storage" ];
              config = {
                size = "1Gi";
                storageClassName = "standard";
              };
            };
          }
        );
        # The same claim under an alias of its own stays apart.
        foreignClaimAliased =
          !lokiFails (
            replicatedWith { }
            // {
              extra.grafana-data = {
                package = pvcPackage;
                aliases = [ "grafanaStorage" ];
                config = {
                  size = "1Gi";
                  storageClassName = "standard";
                };
              };
            }
          );
        noStorageRefused = lokiFails { replicated = true; };
        storageControl = !lokiFails { };
      };
    in
    builtins.all lib.id (builtins.attrValues checks)
    || throw "loki replicas volume refusals: ${builtins.toJSON checks}";

  # With several replicas the package owns the memberlist settings, rule
  # sharding, and the deletion mode, in settings, in tenants.overrides, and
  # as flags. One replica leaves them to the instance.
  loki-replicas-locks =
    let
      both = config: {
        several = lokiFails (replicatedWith config);
        one = lokiFails (
          replicatedWith config
          // {
            replicated = false;
            availability = "none";
          }
        );
      };
      refusedOnlyWithSeveral =
        config:
        both config == {
          several = true;
          one = false;
        };
    in
    (
      !lokiFails (replicatedWith { })
      && refusedOnlyWithSeveral { settings.ruler.enable_sharding = false; }
      && refusedOnlyWithSeveral { settings.limits_config.deletion_mode = "filter-and-delete"; }
      && refusedOnlyWithSeveral { settings.memberlist.join_members = [ "loki-0:7946" ]; }
      && refusedOnlyWithSeveral { settings.memberlist.cluster_label = "other"; }
      && refusedOnlyWithSeveral {
        tenants = {
          enabled = true;
          overrides.team-a.limits.deletion_mode = "filter-only";
        };
      }
      && refusedOnlyWithSeveral { extraArgs = [ "-memberlist.join=loki-0:7946" ]; }
      && refusedOnlyWithSeveral { extraArgs = [ "-ruler.enable-sharding=false" ]; }
      && refusedOnlyWithSeveral { extraArgs = [ "-compactor.deletion-mode=filter-only" ]; }
      && !lokiFails (replicatedWith {
        settings.memberlist.rejoin_interval = "30s";
      })
    )
    || throw "loki replicas locks";

  # Two replicated instances in two namespaces keep their own rings.
  loki-replicas-two-namespaces =
    let
      ms = manifests (mkCluster [
        (
          { ref, ... }:
          {
            instances.logs = lokiInstances ref "logs" (replicatedWith { });
            instances.audit = lokiInstances ref "audit" (replicatedWith { });
          }
        )
      ]);
      memberlists = map (cm: (builtins.fromJSON cm.data."config.yaml").memberlist) (
        builtins.filter (m: m.metadata.name == "loki-config") (ofKind "ConfigMap" ms)
      );
    in
    lib.sort (a: b: a < b) (map (m: m.cluster_label) memberlists) == [
      "audit/loki"
      "logs/loki"
    ]
    &&
      lib.sort (a: b: a < b) (map (m: builtins.head m.join_members) memberlists) == [
        "dns+loki-headless.audit.svc.cluster.local:7946"
        "dns+loki-headless.logs.svc.cluster.local:7946"
      ]
    || throw "loki replicas two namespaces: ${builtins.toJSON memberlists}";

  # Three replicas need three zones at `zone`: two are refused.
  loki-replicas-zones =
    let
      withZones =
        zones:
        mkCluster [
          { cluster.capabilities.availabilityZones = zones; }
          (
            { ref, ... }:
            {
              instances.logs = lokiInstances ref "logs" (replicatedWith { } // { availability = "zone"; });
            }
          )
        ];
    in
    evalFails (withZones [
      "a"
      "b"
    ])
    && !evalFails (withZones [
      "a"
      "b"
      "c"
    ]);

  # With several replicas the rules about one pod keep its `pod` label, and
  # LokiRingMembersMissing compares each pod's view of the ingester ring
  # with the replica count. One replica keeps the rules it had.
  loki-replicas-alerts =
    let
      rulesWith =
        args:
        alertRulesOf "PrometheusRule" "loki" (
          manifests (mkCluster [
            (
              { ref, ... }:
              {
                instances.logs = lokiInstances ref "logs" (
                  args
                  // {
                    deps.prometheus = ref.monitoring.prometheus;
                  }
                );
                instances.monitoring.prometheus.package = prometheusStub;
              }
            )
          ])
        );
      several = rulesWith (replicatedWith { });
      one = rulesWith (
        replicatedWith { }
        // {
          replicated = false;
          availability = "none";
        }
      );
      perPod = name: rules: lib.hasInfix "by (namespace, service, pod)" rules.${name}.expr;
    in
    (
      allSelect ''namespace="logs",service="loki"'' several
      &&
        several.LokiRingMembersMissing.expr
        == ''min by (namespace, service, pod) (loki_ring_members{namespace="logs",service="loki",name="ingester",state="ACTIVE"}) < 3''
      && builtins.all (n: perPod n several) [
        "LokiPodDown"
        "LokiDiskNearlyFull"
        "LokiPodDiskFull"
        "LokiMemoryNearLimit"
      ]
      # One pod down or full is a warning; Loki refuses writes only when
      # two are.
      && several.LokiPodDown.labels.severity == "warning"
      && several.LokiPodDiskFull.labels.severity == "warning"
      &&
        several.LokiDown.expr
        == ''sum by (namespace, service) (up{namespace="logs",service="loki"}) < 2 or absent(up{namespace="logs",service="loki"})''
      && several.LokiDown.labels.severity == "critical"
      &&
        several.LokiIngestionRefusedDiskFull.expr
        == ''count by (namespace, service) (loki_ingester_wal_disk_usage_percent{namespace="logs",service="loki"} >= 0.900000) >= 2''
      && several.LokiIngestionRefusedDiskFull.labels.severity == "critical"
      && !(one ? LokiRingMembersMissing)
      && !(one ? LokiPodDown)
      && !(one ? LokiPodDiskFull)
      && one.LokiIngestionRefusedDiskFull.labels.severity == "critical"
      &&
        one.LokiDown.expr
        == ''sum by (namespace, service) (up{namespace="logs",service="loki"}) == 0 or absent(up{namespace="logs",service="loki"})''
      && !(builtins.any (n: perPod n one) (builtins.attrNames one))
    )
    || throw "loki replicas alerts: ${builtins.toJSON (lib.mapAttrs (_: r: r.expr) several)}";
}
