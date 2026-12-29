# Tests for kix/packages/experimental/loki-microservices: the workloads and
# their counts at each level, the addresses each component dials, the
# gateway's routes, the ring policy, the refusals, the alert rules, and the
# `loki` alias it shares with the loki package. Loki runs in namespace
# `logs` on an s3Bucket stand-in outside the cluster.

{
  lib,
  eval,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  alertRulesOf,
  prometheusStub,
  storageClassImport,
  netpolOn,
  kixKeys,
  ...
}:

let
  msPackage = import ../../../packages/experimental/loki-microservices;
  lokiPackage = import ../../../packages/experimental/loki;
  secretPackage = import ../../../packages/stable/secret;
  pvcPackage = import ../../../packages/stable/persistent-volume-claim;

  # The instances of a loki-microservices in namespace `ns`, with
  # `config` over a `bucketFrom`, beside an s3Bucket stand-in.
  msInstances =
    ref: ns:
    {
      config ? { },
      deps ? { },
      availability ? null,
      extra ? { },
      bucket ? true,
    }:
    extra
    // {
      loki = {
        package = msPackage;
        config = {
          bucketFrom = "2024-01-01";
        }
        // config;
        deps = deps // lib.optionalAttrs bucket { s3Bucket = ref.${ns}.logs-bucket; };
      }
      // lib.optionalAttrs (availability != null) { inherit availability; };
    }
    // lib.optionalAttrs bucket {
      logs-bucket-key = {
        package = secretPackage;
        config.stringData = {
          accessKeyId = "GK0123456789abcdef01234567";
          secretAccessKey = "not-a-real-secret-0123456789abcdef";
        };
      };
      logs-bucket.package = eval.mkImport {
        scope = "namespace";
        out = {
          url = "https://s3.example.net";
          bucket = "logs-${ns}";
          region = "eu-west-1";
          credentials = ref.${ns}.logs-bucket-key;
        };
      };
    };

  msCluster =
    args:
    mkCluster [
      (
        { ref, ... }:
        {
          instances.logs = msInstances ref "logs" args;
        }
      )
    ];
  msFails = args: evalFails (msCluster args);
  msManifests = args: manifests (msCluster args);

  configOf = ms: builtins.fromJSON (byName "loki-config" (ofKind "ConfigMap" ms)).data."config.yaml";
  workloadsOf =
    ms:
    builtins.listToAttrs (
      map (w: lib.nameValuePair w.metadata.name w) (
        builtins.filter (w: w.metadata.namespace == "logs") (
          ofKind "Deployment" ms ++ ofKind "StatefulSet" ms
        )
      )
    );
  argsOf = w: (builtins.head w.spec.template.spec.containers).args or [ ];
  replicasOf = ms: lib.mapAttrs (_: w: w.spec.replicas) (workloadsOf ms);

  rule = {
    alert = "Errors";
    expr = ''sum(rate({app="shop"} |= "error" [5m])) > 1'';
    labels.severity = "warning";
  };
  withRules = {
    rules.fake.shop.groups = [
      {
        name = "shop";
        rules = [ rule ];
      }
    ];
    settings.ruler.alertmanager_url = "http://alertmanager.example.net:9093";
  };
in
{
  # Every component runs, each in a workload of its own, with the counts
  # its `replicas` option takes from the level: two of each, three
  # ingesters, one compactor at `node` (the test cluster's level), and one
  # of each at `none`. The ingester ring keeps each stream on three
  # ingesters, and on one with one.
  loki-microservices-components =
    let
      every = withRules // {
        patternIngester.enabled = true;
      };
      node = msManifests { config = every; };
      none = msManifests {
        config = every;
        availability = "none";
      };
      want = {
        loki-distributor = 2;
        loki-ingester = 3;
        loki-querier = 2;
        loki-query-frontend = 2;
        loki-query-scheduler = 2;
        loki-index-gateway = 2;
        loki-compactor = 1;
        loki-ruler = 2;
        loki-pattern-ingester = 2;
        loki-gateway = 2;
      };
    in
    (
      replicasOf node == want
      && replicasOf none == lib.mapAttrs (_: _: 1) want
      && (configOf node).common.replication_factor == 3
      && (configOf none).common.replication_factor == 1
      && builtins.all (
        w:
        w.metadata.name == "loki-gateway"
        || builtins.elem "-target=${lib.removePrefix "loki-" w.metadata.name}" (argsOf w)
      ) (builtins.attrValues (workloadsOf node))
    )
    || throw "loki-microservices components: ${
      builtins.toJSON {
        node = replicasOf node;
        none = replicasOf none;
      }
    }";

  # The ruler runs only with `rules`, and the pattern ingester only with
  # `patternIngester.enabled`, off by default, which config.yaml follows.
  # The gateway routes the rules API only to a ruler that runs.
  loki-microservices-optional-components =
    let
      plain = msManifests { };
      ruled = msManifests {
        config = withRules // {
          patternIngester.enabled = true;
        };
      };
      gatewayConf = ms: (byName "loki-gateway" (ofKind "ConfigMap" ms)).data."nginx.conf";
    in
    (
      !(workloadsOf plain ? loki-ruler)
      && !(workloadsOf plain ? loki-pattern-ingester)
      && (configOf plain).pattern_ingester.enabled == false
      && workloadsOf ruled ? loki-ruler
      && workloadsOf ruled ? loki-pattern-ingester
      && (configOf ruled).pattern_ingester.enabled == true
      && (configOf ruled).ruler.enable_sharding == true
      && !(lib.hasInfix "upstream ruler" (gatewayConf plain))
      && lib.hasInfix "location = /loki/api/v1/rules" (gatewayConf ruled)
    )
    || throw "loki-microservices optional components";

  # Each component dials the compactor, the index gateways, and the
  # queriers through their Services only when it needs them, so Kix
  # derives those flows for it alone. Deletes stay on: the compactor is one
  # pod, so its delete requests are one store.
  loki-microservices-addresses =
    let
      ms = msManifests { config = withRules; };
      ws = workloadsOf ms;
      has = w: prefix: builtins.any (lib.hasPrefix prefix) (argsOf ws.${w});
      compactor = "-common.compactor-grpc-address=loki-compactor-grpc.logs.svc.";
      portsOf = svc: map (p: p.port) (byName svc (ofKind "Service" ms)).spec.ports;
      gatewayConf = (byName "loki-gateway" (ofKind "ConfigMap" ms)).data."nginx.conf";
      indexGateway = "-tsdb.shipper.index-gateway-client.server-address=dns+loki-index-gateway-headless.logs.svc.";
      tail = "-frontend.tail-proxy-url=http://loki-querier.logs.svc.";
      cfg = configOf ms;
    in
    (
      has "loki-querier" compactor
      && has "loki-query-frontend" compactor
      && has "loki-ruler" compactor
      && !(has "loki-distributor" compactor)
      && !(has "loki-ingester" compactor)
      && has "loki-querier" indexGateway
      && has "loki-ruler" indexGateway
      && !(has "loki-query-frontend" indexGateway)
      && has "loki-query-frontend" tail
      && !(has "loki-querier" tail)
      && !(cfg.limits_config ? deletion_mode)
      && cfg.index_gateway.mode == "simple"
      && cfg.memberlist.join_members == [ "dns+loki-memberlist.logs.svc.cluster.local:7946" ]
      && cfg.memberlist.cluster_label == "logs/loki/loki-microservices"
      && !(cfg ? frontend)
      && !(cfg ? frontend_worker)
      # The gateway reaches the compactor's HTTP port, and the components
      # that filter deletes its gRPC port, each through a Service of its
      # own.
      && portsOf "loki-compactor" == [ 3100 ]
      && portsOf "loki-compactor-grpc" == [ 9095 ]
      && lib.hasInfix "server loki-compactor.logs.svc.cluster.local:3100;" gatewayConf
      && lib.hasInfix "proxy_max_temp_file_size 0;" gatewayConf
    )
    || throw "loki-microservices addresses: ${builtins.toJSON (lib.mapAttrs (_: argsOf) ws)}";

  # Rule files are mounted on the rulers only; the runtime overrides on
  # every component, which reads its limits from them. The bucket guard
  # runs on the compactor alone, and gets tenants.enabled to record.
  loki-microservices-mounts =
    let
      ms = msManifests {
        config = withRules // {
          tenants.overrides.fake.limits.ingestion_rate_mb = 8;
        };
      };
      volumesOf = w: map (v: v.name) (w.spec.template.spec.volumes or [ ]);
      ws = lib.removeAttrs (workloadsOf ms) [ "loki-gateway" ];
      # The compactor's bucket guard records and checks tenants.enabled.
      guardEnv =
        built:
        builtins.listToAttrs (
          map (e: lib.nameValuePair e.name (e.value or null))
            (builtins.head (workloadsOf built).loki-compactor.spec.template.spec.initContainers).env
        );
    in
    (
      builtins.all (w: builtins.elem "runtime" (volumesOf w)) (builtins.attrValues ws)
      && builtins.elem "rules-fake" (volumesOf ws.loki-ruler)
      && !(builtins.elem "rules-fake" (volumesOf ws.loki-querier))
      && builtins.elem "bucket-guard" (volumesOf ws.loki-compactor)
      && (ws.loki-compactor.spec.template.spec.initContainers or [ ]) != [ ]
      && !(ws.loki-ingester.spec.template.spec ? initContainers)
      && guardEnv ms ? TENANTS_FILE
      && guardEnv ms ? TENANTS_ENABLED
      && (guardEnv ms).TENANTS_ENABLED == "false"
      &&
        (guardEnv (msManifests {
          config.tenants.enabled = true;
        })).TENANTS_ENABLED == "true"
    )
    || throw "loki-microservices mounts: ${builtins.toJSON (lib.mapAttrs (_: volumesOf) ws)}";

  # An image.tag older than Loki 3.7.0 is refused, as in the loki package:
  # the bucket settings set a key those releases do not know.
  loki-microservices-image-before-3-7 =
    let
      tagged = tag: {
        config.image = {
          inherit tag;
          digest = null;
        };
      };
    in
    (msFails (tagged "3.6.23") && !msFails (tagged "3.7.0") && !msFails { })
    || throw "loki-microservices image before 3.7";

  # The refusals, each beside the instance it differs from.
  loki-microservices-refusals =
    !msFails { }
    # No bucket: the dependency is required.
    && msFails { bucket = false; }
    && msFails { config.bucketFrom = null; }
    # Every ingester count builds; below three each stream is on one.
    && !msFails { config.ingester.replicas = 1; }
    && !msFails { config.ingester.replicas = 2; }
    && !msFails { config.ingester.replicas = 3; }
    # A filesystem period would leave logs on one pod's claim.
    && msFails {
      config.settings.schema_config.configs = [
        {
          from = "2023-01-01";
          store = "tsdb";
          object_store = "filesystem";
          schema = "v13";
          index = {
            prefix = "index_";
            period = "24h";
          };
        }
        {
          from = "2024-01-01";
          store = "tsdb";
          object_store = "s3";
          schema = "v13";
          index = {
            prefix = "index_";
            period = "24h";
          };
        }
      ];
    }
    && !msFails {
      config.settings.schema_config.configs = [
        {
          from = "2024-01-01";
          store = "tsdb";
          object_store = "s3";
          schema = "v13";
          index = {
            prefix = "loki_index_";
            period = "24h";
          };
        }
      ];
    };

  # The paths and flags the package computes are refused in `settings` and
  # `extraArgs`, beside a setting and a flag it leaves alone.
  loki-microservices-locks =
    let
      settings = s: msFails { config.settings = s; };
      flag = f: msFails { config.extraArgs = [ f ]; };
      sharding =
        c:
        msFails {
          config =
            withRules
            // c
            // {
              settings = lib.recursiveUpdate withRules.settings { ruler.enable_sharding = false; };
            };
        };
    in
    !msFails { config = withRules; }
    && settings { index_gateway.mode = "ring"; }
    && settings { server.grpc_listen_port = 9096; }
    && settings { frontend.scheduler_address = "scheduler:9095"; }
    && settings { frontend.downstream_url = "http://querier:3100"; }
    && settings { frontend_worker.scheduler_address = "scheduler:9095"; }
    && settings { frontend_worker.frontend_address = "frontend:9095"; }
    && settings { frontend.tail_proxy_url = "http://querier:3100"; }
    && settings { common.compactor_grpc_address = "compactor:9095"; }
    && settings { storage_config.tsdb_shipper.index_gateway_client.server_address = "x:9095"; }
    && settings { pattern_ingester.enabled = false; }
    && settings { memberlist.join_members = [ "x:7946" ]; }
    && !settings { querier.max_concurrent = 8; }
    # ruler.enable_sharding is the package's while two rulers share the
    # groups, and the user's with one ruler.
    && sharding { ruler.replicas = 2; }
    && !sharding { ruler.replicas = 1; }
    && flag "-target=all"
    && flag "-common.compactor-grpc-address=x:9095"
    && flag "-querier.scheduler-address=x:9095"
    && flag "-frontend.tail-proxy-url=http://x"
    && flag "-index-gateway.mode=ring"
    && flag "-pattern-ingester.enabled=false"
    && flag "-server.grpc-listen-port=9096"
    && flag "-memberlist.join=x:7946"
    && flag "-ruler.enable-sharding=false"
    && !flag "-log.format=json";

  # Under default deny, the ring policy lets every component pod reach the
  # others on gRPC and gossip, and selects no gateway pod.
  loki-microservices-ring-policy =
    let
      ms = manifests (mkCluster [
        netpolOn
        (
          { ref, ... }:
          {
            instances.logs = msInstances ref "logs" { };
          }
        )
      ]);
      policy = lib.findFirst (m: m.metadata.name == "loki-ring") null ms;
      text = builtins.toJSON policy;
      gatewayLabels = (workloadsOf ms).loki-gateway.spec.template.metadata.labels;
      distributorLabels = (workloadsOf ms).loki-distributor.spec.template.metadata.labels;
    in
    (
      policy != null
      && lib.hasInfix "9095" text
      && lib.hasInfix "7946" text
      && lib.hasInfix ''"app.kubernetes.io/part-of":"memberlist"'' text
      && distributorLabels."app.kubernetes.io/part-of" or null == "memberlist"
      && !(gatewayLabels ? "app.kubernetes.io/part-of")
    )
    || throw "loki-microservices ring policy: ${text}";

  # The rules render under the instance's name over its PodMonitor's job,
  # and not without a prometheus dependency or with metrics off. The ring
  # rule needs more than one ingester, and the ruler rules need `rules`.
  loki-microservices-alerts =
    let
      rulesWith =
        {
          config ? { },
          availability ? null,
          prom ? true,
        }:
        alertRulesOf "PrometheusRule" "loki" (
          manifests (mkCluster [
            (
              { ref, ... }:
              {
                instances.monitoring = lib.optionalAttrs prom { prometheus.package = prometheusStub; };
                instances.logs = msInstances ref "logs" (
                  {
                    inherit config;
                    deps = lib.optionalAttrs prom { prometheus = ref.monitoring.prometheus; };
                  }
                  // lib.optionalAttrs (availability != null) { inherit availability; }
                );
              }
            )
          ])
        );
      node = rulesWith { config = withRules; };
      none = rulesWith { availability = "none"; };
      sel = ''namespace="logs",job="logs/loki"'';
    in
    (
      node != null
      && builtins.all (n: lib.hasInfix sel node.${n}.expr) (builtins.attrNames node)
      && node ? LokiRingMembersMissing
      && node ? LokiRuleEvaluationFailing
      && node ? LokiPodDiskFull
      && lib.hasInfix ''container="querier"'' node.LokiMemoryNearLimit.expr
      && lib.hasInfix ''sum by (namespace, job, container) (up{${sel},container="ingester"}) < 2'' node.LokiDown.expr
      && !(none ? LokiRingMembersMissing)
      && !(none ? LokiRuleEvaluationFailing)
      && !(none ? LokiPodDiskFull)
      && lib.hasInfix ''container="ingester"}) < 1'' none.LokiDown.expr
      && rulesWith { prom = false; } == null
      && rulesWith { config.metrics.enabled = false; } == null
    )
    || throw "loki-microservices alerts: ${
      builtins.toJSON (if node == null then null else builtins.attrNames node)
    }";

  # Under one instance name, the loki package's pods and this package's
  # carry different memberlist labels, so the two never share a ring while
  # one replaces the other. The loki package runs three pods here, on the
  # same bucket.
  loki-microservices-ring-apart-from-loki =
    let
      labelOf =
        package:
        (configOf (
          manifests (mkCluster [
            (
              { ref, ... }:
              {
                instances.logs = msInstances ref "logs" { } // {
                  loki = (msInstances ref "logs" { }).loki // {
                    inherit package;
                  };
                };
              }
            )
          ])
        )).memberlist.cluster_label;
      ms = labelOf msPackage;
      mono = labelOf lokiPackage;
    in
    (ms == "logs/loki/loki-microservices" && mono == "logs/loki")
    || throw "loki-microservices ring apart from loki: ${builtins.toJSON { inherit ms mono; }}";

  # Under one instance name, the Service named after the instance selects
  # only its own package's pods, in either package. So do every Service,
  # PodDisruptionBudget, and policy to the bucket of loki-microservices.
  # The selector labels alone would select both packages' pods: that is
  # the negative control. The loki package's StatefulSet, and its
  # headless Service and PodDisruptionBudget, keep those labels alone.
  loki-microservices-selectors-apart-from-loki =
    let
      built =
        package:
        manifests (mkCluster [
          netpolOn
          (
            { ref, ... }:
            {
              instances.logs = msInstances ref "logs" { } // {
                loki = (msInstances ref "logs" { }).loki // {
                  inherit package;
                };
              };
            }
          )
        ]);
      inLogs = builtins.filter (m: m.metadata.namespace or null == "logs");
      podLabelsOf =
        ms:
        map (w: w.spec.template.metadata.labels) (
          inLogs (ofKind "Deployment" ms ++ ofKind "StatefulSet" ms)
        );
      matches =
        selector: labels: lib.all (k: (labels.${k} or null) == selector.${k}) (builtins.attrNames selector);
      msSelectors =
        map (s: s.spec.selector) (builtins.filter (s: s.spec ? selector) (inLogs (ofKind "Service" ms)))
        ++ map (p: p.spec.endpointSelector.matchLabels) (
          builtins.filter (p: lib.hasSuffix "-object-storage" p.metadata.name) (
            inLogs (ofKind "CiliumNetworkPolicy" ms)
          )
        )
        ++ map (p: p.spec.selector.matchLabels) (inLogs (ofKind "PodDisruptionBudget" ms));
      monoSelectors = [ (byName "loki" (ofKind "Service" mono)).spec.selector ];
      ms = built msPackage;
      mono = built lokiPackage;
      apart =
        own: other: selectors:
        selectors != [ ]
        && builtins.all (s: builtins.any (matches s) (podLabelsOf own)) selectors
        && !(builtins.any (s: builtins.any (matches s) (podLabelsOf other)) selectors);
      instanceOnly = {
        "app.kubernetes.io/instance" = "loki";
        "app.kubernetes.io/name" = "loki";
      };
    in
    (
      apart ms mono msSelectors
      && apart mono ms monoSelectors
      && builtins.length msSelectors > 10
      && !(apart mono ms [ instanceOnly ])
      # Kubernetes cannot change a StatefulSet's selector, so the loki
      # package's keeps the instance labels alone, and its headless
      # Service follows it.
      && (byName "loki" (ofKind "StatefulSet" mono)).spec.selector.matchLabels == instanceOnly
      && (byName "loki-headless" (ofKind "Service" mono)).spec.selector == instanceOnly
    )
    || throw "loki-microservices selectors apart from loki: ${
      builtins.toJSON {
        ms = msSelectors;
        mono = monoSelectors;
        policies = map (p: p.spec) (inLogs (ofKind "CiliumNetworkPolicy" mono));
      }
    }";

  # Two instances in two namespaces keep their names, rings, and buckets
  # apart.
  loki-microservices-two-namespaces =
    let
      ms = manifests (mkCluster [
        (
          { ref, ... }:
          {
            instances.logs = msInstances ref "logs" { };
            instances.audit = msInstances ref "audit" { };
          }
        )
      ]);
      cfgs = map (cm: builtins.fromJSON cm.data."config.yaml") (
        builtins.filter (m: m.metadata.name == "loki-config") (ofKind "ConfigMap" ms)
      );
    in
    lib.sort (a: b: a < b) (map (c: c.memberlist.cluster_label) cfgs) == [
      "audit/loki/loki-microservices"
      "logs/loki/loki-microservices"
    ]
    &&
      lib.sort (a: b: a < b) (map (c: c.common.storage.s3.bucketnames) cfgs) == [
        "logs-audit"
        "logs-logs"
      ]
    || throw "loki-microservices two namespaces";

  # Each optional dependency absent: no storageClasses, alertmanager,
  # prometheusServer, or prometheus, and the claims fall back to the
  # cluster's default class; with the class import, they take its class.
  loki-microservices-optional-dependencies =
    let
      plain = workloadsOf (msManifests { });
      classed = workloadsOf (
        manifests (mkCluster [
          (
            { ref, ... }:
            {
              instances.logs = msInstances ref "logs" {
                deps.storageClasses = ref.logs.standard-class;
                extra.standard-class = storageClassImport "standard";
              };
            }
          )
        ])
      );
      classOf = w: (builtins.head w.spec.volumeClaimTemplates).spec.storageClassName or null;
    in
    (
      classOf plain.loki-ingester == null
      && classOf classed.loki-ingester == "standard"
      && classOf classed.loki-compactor == "standard"
    )
    || throw "loki-microservices optional dependencies";

  # Every pod of both Loki packages, the gateway's too, gets the class of
  # deps.priorityClass, and none without it.
  loki-priority-class =
    let
      classes =
        package: config: deps:
        let
          cluster = mkCluster [
            (
              { ref, ... }:
              let
                instances = msInstances ref "logs" {
                  inherit config;
                  deps = deps ref;
                  extra.logs-first = {
                    package = import ../../../packages/stable/priority-class;
                    config.value = 1000;
                  };
                };
              in
              {
                instances.logs = lib.recursiveUpdate instances { loki = { inherit package; }; };
              }
            )
          ];
        in
        lib.mapAttrs (_: w: w.spec.template.spec.priorityClassName or null) (
          workloadsOf (manifests cluster)
        );
      every = withRules // {
        patternIngester.enabled = true;
      };
      wired = ref: { priorityClass = ref.logs.logs-first; };
      all = classes msPackage every wired;
      single = classes lokiPackage withRules wired;
      without = classes msPackage every (_: { }) // classes lokiPackage withRules (_: { });
    in
    (
      builtins.length (builtins.attrNames all) == 10
      && all ? loki-gateway
      && builtins.length (builtins.attrNames single) == 1
      && lib.unique (builtins.attrValues all ++ builtins.attrValues single) == [ "logs-first" ]
      && lib.unique (builtins.attrValues without) == [ null ]
    )
    || throw "Loki's priority class: ${builtins.toJSON { inherit all single without; }}";

  # The compactor's bucket guard refuses a later `bucketFrom`, so every
  # other Loki workload requires the compactor and rolls out after it.
  # The gateway reads no bucket and does not wait.
  loki-microservices-guard-order =
    let
      cluster = msCluster { config = withRules; };
      compactorHash = builtins.unsafeDiscardStringContext cluster.instances.logs.loki.raw.compactor.out.identityHash;
      requiresCompactor =
        w: lib.hasInfix "requires:${compactorHash}" (w.metadata.annotations.${kixKeys.dependsOn} or "");
      ws = workloadsOf (manifests cluster);
      others = lib.removeAttrs ws [
        "loki-compactor"
        "loki-gateway"
      ];
    in
    (
      others != { }
      && builtins.all requiresCompactor (builtins.attrValues others)
      && !(requiresCompactor ws.loki-compactor)
      && !(requiresCompactor ws.loki-gateway)
    )
    || throw "loki-microservices guard order: ${
      builtins.toJSON (lib.mapAttrs (_: w: w.metadata.annotations.${kixKeys.dependsOn} or "") ws)
    }";

  # At `zone` the three ingesters need three zones: two are refused. With
  # more ingesters than zones, which `replicasPerDomain` allows, two
  # copies of a stream can share a zone, and the build warns; six
  # ingesters in six zones do not.
  loki-microservices-zones =
    let
      withZones =
        zones: config: shared:
        mkCluster [
          { cluster.capabilities.availabilityZones = zones; }
          (
            { ref, ... }:
            let
              base = msInstances ref "logs" {
                inherit config;
                availability = "zone";
              };
            in
            {
              instances.logs = base // {
                loki =
                  base.loki
                  // lib.optionalAttrs shared {
                    replicasPerDomain."StatefulSet/loki-ingester" = {
                      count = 2;
                      reason = "test";
                    };
                  };
              };
            }
          )
        ];
      three = [
        "a"
        "b"
        "c"
      ];
      six = three ++ [
        "d"
        "e"
        "f"
      ];
      warned =
        cluster:
        builtins.any (
          w: lib.hasSuffix "ingestersShareZones" (w.rule or "")
        ) cluster.instances.logs.loki._diagnostics.warnings;
    in
    (
      evalFails (
        withZones [
          "a"
          "b"
        ] { } false
      )
      && !evalFails (withZones three { } false)
      && !warned (withZones three { } false)
      && warned (withZones three { ingester.replicas = 6; } true)
      && !warned (withZones six { ingester.replicas = 6; } false)
    )
    || throw "loki-microservices zones";

  # Both packages answer `loki`. With both in availablePackages, a consumer
  # that demands `loki` without wiring is refused. The control: with either
  # package alone on the shelf, the same cluster evaluates, so the refusal
  # comes from the ambiguity. Declaring the instance chooses one, whose
  # `out` gives the gateway's address for queries and pushes alike.
  loki-microservices-alias =
    let
      consumer = {
        meta.version = "test";
        build =
          {
            self,
            scope,
            loki,
            ...
          }:
          {
            cm = scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "reader";
              data = {
                url = loki.out.serviceUrl;
                push = loki.out.pushUrl;
                tenants = builtins.toJSON loki.out.tenants;
              };
            };
            root = self.cm;
          };
      };
      # Kix adds a shelf package with its defaults, so the shelf copies set
      # `bucketFrom`, the one option both need.
      withDay =
        package:
        lib.setFunctionArgs (
          args:
          let
            built = package args;
          in
          built
          // {
            options = built.options // {
              bucketFrom = built.options.bucketFrom // {
                default = "2024-01-01";
              };
            };
          }
        ) (lib.functionArgs package);
      shelfCluster =
        shelf: declared:
        mkCluster [
          { cluster.availability.default = "none"; }
          (
            { ref, ... }:
            {
              availablePackages = shelf;
              # What either package needs beside it at `none`: a bucket
              # for loki-microservices, and a claim for the loki package.
              instances.logs = {
                reader.package = consumer;
                standard-class = storageClassImport "standard";
                storage = {
                  package = pvcPackage;
                  config = {
                    size = "1Gi";
                    storageClassName = "standard";
                  };
                };
                inherit (msInstances ref "logs" { }) logs-bucket-key;
                logs-bucket = (msInstances ref "logs" { }).logs-bucket // {
                  aliases = [ "s3Bucket" ];
                };
              }
              // lib.optionalAttrs declared {
                loki = (msInstances ref "logs" { }).loki // {
                  optional = true;
                };
              };
            }
          )
        ];
      both = {
        loki = withDay lokiPackage;
        loki-microservices = withDay msPackage;
      };
      chosen = byName "reader" (ofKind "ConfigMap" (manifests (shelfCluster both true)));
    in
    (
      evalFails (shelfCluster both false)
      && !evalFails (shelfCluster { inherit (both) loki; } false)
      && !evalFails (shelfCluster { inherit (both) loki-microservices; } false)
      && chosen.data.url == "http://loki.logs.svc.cluster.local:3100"
      && chosen.data.push == chosen.data.url
      &&
        chosen.data.tenants == builtins.toJSON {
          enabled = false;
          multiTenantQueries = false;
        }
    )
    || throw "loki-microservices alias: ${builtins.toJSON chosen}";
}
