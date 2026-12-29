# The loki-microservices package's options. default.nix holds the
# package's documentation. The options it shares with the loki package
# come from ../loki/options.nix.
{
  lib,
  kix,
  release,
  availability,
}:
let
  shared = import ../loki/options.nix { inherit lib kix release; };

  replicasOption =
    {
      what,
      table,
      text,
      more ? "",
    }:
    lib.mkOption {
      type = lib.types.ints.positive;
      default = kix.availability.pick availability table;
      defaultText = lib.literalMD text;
      description = "Number of ${what} pods.${more}";
    };

  # Two pods above `none`, so one can stop while the other serves.
  twoAboveNone = {
    none = 1;
    pod = 2;
    node = 2;
    zone = 2;
  };

  storageSize =
    { what, default }:
    lib.mkOption {
      type = kix.types.quantity;
      inherit default;
      example = "20Gi";
      description = "Size of each ${what} pod's PersistentVolumeClaim. Kubernetes cannot resize a StatefulSet's `volumeClaimTemplates` in place, so changing it does not resize existing claims.";
    };

  # Return the options of one component: its replica count (when it has
  # one), its resources, and, for a StatefulSet with a claim, its size.
  component =
    {
      what,
      replicas ? null,
      requests,
      limits,
      storage ? null,
    }:
    lib.optionalAttrs (replicas != null) {
      replicas = replicasOption ({ inherit what; } // replicas);
    }
    // {
      resources = kix.options.resources {
        inherit requests limits;
        description = "Requests and limits of each ${what} pod. Each field keeps its default until set, and null removes a default.";
      };
    }
    // lib.optionalAttrs (storage != null) {
      storage.size = storageSize ({ inherit what; } // storage);
    };

  twoReplicas = {
    table = twoAboveNone;
    text = "1 at availability `none`, otherwise 2";
  };
in
{
  inherit (shared)
    image
    env
    bucketGuard
    retention
    tenants
    rules
    healthCheck
    ;

  # `metrics.maxCompactionAge`, `requestErrorRatio`, and
  # `requestErrorMinRate` mean what they mean in the loki package.
  inherit (shared) metrics;

  bucketFrom = shared.bucketFrom // {
    description = ''
      First UTC day (`YYYY-MM-DD`) of Loki's schema period in
      `deps.s3Bucket`. Required. Every schema period is in the bucket, so
      Loki finds no logs from before this day. For a new instance, any day
      up to the first deploy. To read a bucket the loki package or another
      Loki wrote, the day its first bucket period starts, with its periods
      restated in `settings.schema_config.configs`. Do not move it once the
      day has begun: the `bucket-guard` init container of the compactor
      refuses a later day, which would hide the logs between the two days.
      The other components roll out only after the compactor is ready, so
      the refusal stops the deploy before them. Their pods read the shared
      config map, which is updated first, so one that restarts before the
      day is set back reads the refused day.
    '';
  };

  settings = shared.settings // {
    description = ''
      Loki configuration (`config.yaml` keys) merged over the package's
      own, read by every component. A null removes a key the package sets.
      A list replaces the package's list whole, so a new
      `schema_config.configs` period restates the earlier ones.

      The package locks the paths the loki package's `settings` option
      lists for an instance with `deps.s3Bucket`, and the ones this
      package computes for its components: `memberlist.join_members`,
      `memberlist.bind_port`, `memberlist.cluster_label`,
      `pattern_ingester.enabled`, `index_gateway.mode`,
      `common.compactor_grpc_address`, `common.compactor_address`,
      `frontend.tail_proxy_url`, `frontend.scheduler_address`,
      `frontend.downstream_url`, `frontend_worker.scheduler_address`,
      `frontend_worker.frontend_address`, and
      `storage_config.tsdb_shipper.index_gateway_client.server_address`,
      and `ruler.enable_sharding` with several ruler pods. Setting one,
      or replacing a key above it, fails evaluation. Every schema period
      must use the bucket (`object_store = "s3"`) and the TSDB store, and
      one must start on `bucketFrom`.

      Loki runs with `-config.expand-env=true`, so `''${NAME}` in a value
      reads the container's env var NAME (set it through `env`); an unset
      variable becomes an empty string. Write `$$` for a literal `$`.
    '';
  };

  extraArgs = shared.extraArgs // {
    description = ''
      Flags appended after the package's own, on every Loki component.
      Loki applies flags after its config file, so each flag that sets a
      path `settings` may not set fails evaluation, as in the loki package,
      along with `-target`, `-config.file`, `-config.expand-env`,
      `-memberlist.join`, `-memberlist.bind-port`,
      `-memberlist.cluster-label`, `-pattern-ingester.enabled`,
      `-index-gateway.mode`, `-common.compactor-grpc-address`,
      `-common.compactor-address`, `-frontend.tail-proxy-url`,
      `-frontend.scheduler-address`, `-frontend.downstream-url`,
      `-querier.scheduler-address`, `-querier.frontend-address`,
      `-tsdb.shipper.index-gateway-client.server-address`, and
      `-ruler.enable-sharding`.
    '';
  };

  storage.storageClassName = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = "StorageClass of the claims of the ingester, index gateway, compactor, and ruler pods. When `null`, Kix uses the `storageClasses` dependency if one is bound, or the cluster's default StorageClass.";
  };

  distributor = component {
    what = "distributor";
    replicas = twoReplicas;
    requests = {
      cpu = "100m";
      memory = "128Mi";
    };
    limits = {
      cpu = "1";
      memory = "512Mi";
    };
  };

  ingester = component {
    what = "ingester";
    replicas = {
      table = {
        none = 1;
        pod = 3;
        node = 3;
        zone = 3;
      };
      text = "1 at availability `none`, otherwise 3";
      more = " From 3, Loki keeps each stream on three of them and takes a push that two accept, so one can stop. Below 3, each stream is on one ingester, and while it stops the pushes of its streams are refused. At availability `zone`, more ingesters than zones (which `replicasPerDomain` allows) can put two copies of a stream in one zone, and the build warns.";
    };
    # Unflushed chunks stay in memory for up to two hours
    # (`ingester.chunk_max_age`).
    requests = {
      cpu = "100m";
      memory = "256Mi";
    };
    limits = {
      cpu = "1";
      memory = "1Gi";
    };
    storage.default = "10Gi";
  };

  querier = component {
    what = "querier";
    replicas = twoReplicas;
    requests = {
      cpu = "100m";
      memory = "256Mi";
    };
    limits = {
      cpu = "1";
      memory = "1Gi";
    };
  };

  queryFrontend = component {
    what = "query frontend";
    replicas = twoReplicas;
    # The five results caches take up to 50 MB of memory each
    # (`query_range.results_cache.cache.embedded_cache.max_size_mb`).
    requests = {
      cpu = "50m";
      memory = "128Mi";
    };
    limits = {
      cpu = "1";
      memory = "512Mi";
    };
  };

  queryScheduler = component {
    what = "query scheduler";
    replicas = twoReplicas;
    requests = {
      cpu = "50m";
      memory = "64Mi";
    };
    limits = {
      cpu = "500m";
      memory = "256Mi";
    };
  };

  indexGateway = component {
    what = "index gateway";
    replicas = twoReplicas;
    requests = {
      cpu = "50m";
      memory = "128Mi";
    };
    limits = {
      cpu = "1";
      memory = "512Mi";
    };
    storage.default = "10Gi";
  };

  compactor = component {
    what = "compactor";
    requests = {
      cpu = "50m";
      memory = "128Mi";
    };
    limits = {
      cpu = "1";
      memory = "1Gi";
    };
    storage.default = "10Gi";
  };

  ruler = component {
    what = "ruler";
    replicas = twoReplicas;
    requests = {
      cpu = "50m";
      memory = "128Mi";
    };
    limits = {
      cpu = "1";
      memory = "512Mi";
    };
    storage.default = "5Gi";
  };

  patternIngester =
    component {
      what = "pattern ingester";
      replicas = twoReplicas;
      requests = {
        cpu = "50m";
        memory = "128Mi";
      };
      limits = {
        cpu = "1";
        memory = "512Mi";
      };
    }
    // {
      enabled = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Run the pattern ingester, which finds the patterns in each stream's lines for Grafana's Logs Drilldown app (`pattern_ingester.enabled`). Off by default: Loki 3.7.11 can start a distributor whose pattern-ingester tee has no tenant configs, and that distributor then crashes on its first push a pattern ingester accepts, and restarts. The process dies, so LokiPanics, which counts recovered panics, does not fire. The loki package always runs the pattern ingester.";
      };
    };

  gateway =
    component {
      what = "gateway";
      replicas = twoReplicas;
      requests = {
        cpu = "50m";
        memory = "32Mi";
      };
      limits = {
        cpu = "500m";
        memory = "128Mi";
      };
    }
    // {
      image = kix.options.image {
        repository = "docker.io/nginxinc/nginx-unprivileged";
        tag = "1.30.6-alpine";
        digest = "sha256:f5116ed4606f3eb015dd4a8e28cb9b351476dc0ad4bc6e9f93b19cec130cdf03";
        description = "nginx image of the gateway, which routes each request of Loki's HTTP API to the component that serves it.";
      };
    };
}
