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
    }:
    {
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
      }
      // lib.optionalAttrs bucket { deps.s3Bucket = ref.${ns}.logs-bucket; };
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
    kixlib = helpers.loadCaughtFull ../../vocab { inherit lib; };
  };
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

  # Restated schema periods must keep the claim before bucketFrom and the
  # bucket from it on, with a period starting on bucketFrom. A later s3
  # period, such as a schema upgrade, is accepted.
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
    && lokiFails (configs [
      (period "2024-04-01" "s3")
      (period "2026-01-01" "s3")
    ])
    && lokiFails (configs [ (period "2024-04-01" "filesystem") ])
    && lokiFails (configs [
      (period "2024-04-01" "filesystem")
      (period "2026-02-01" "s3")
    ])
    # The guard finds tables by the package's prefix and 24h period.
    && lokiFails (configs [
      (period "2024-04-01" "filesystem")
      (lib.recursiveUpdate (period "2026-01-01" "s3") { index.prefix = "loki_"; })
    ])
    && lokiFails (configs [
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
      && says onBucket "LokiChunkFlushFailing" "its bucket"
      && says onBucket "LokiRetentionStale" "its bucket keeps growing"
      && says onClaim "LokiDiskNearlyFull" "Shorten retention.period"
      && says onClaim "LokiChunkFlushFailing" "its volume"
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
      guardEnv = builtins.listToAttrs (map (e: lib.nameValuePair e.name (e.value or null)) guard.env);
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

  # Refusals read through their text: K8214 for the old retention keys, and
  # a key in settings pointing at the dependency's credentials.
  loki-refusal-texts =
    let
      oldRetention = refusalOf { config.settings.limits_config.retention_period = "720h"; };
      inlineKey = refusalOf (withBucket {
        settings.common.storage.s3.secret_access_key = "inline";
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
}
