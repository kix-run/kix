# loki-microservices: Grafana Loki in microservices mode, each component
# as a workload of its own, with every log in an S3 bucket.
#
# Installs, in the instance's namespace: Deployments of distributors,
# queriers, query frontends, query schedulers, and the gateway;
# StatefulSets of ingesters, index gateways, the compactor, rulers (with
# `rules`), and pattern ingesters (with `patternIngester.enabled`); one
# config.yaml every component reads with its own `-target`; the Services
# the components and the gateway dial; and the policy of their ring
# traffic. root = the gateway's Service.
#
# Dependencies:
#   s3Bucket (required)    the `s3Bucket` contract
#                          (kix.contracts.experimental.s3Bucket), such as a
#                          garage-bucket instance. Every chunk, index
#                          table, and delete request is in the bucket.
#   storageClasses (optional)
#                          the class of the ingester, index gateway,
#                          compactor, and ruler claims, when
#                          `storage.storageClassName` is null
#   prometheus (optional)  a PodMonitor on every Loki component, and the
#                          alerts below
#   alertmanager (optional)
#                          where the rulers send the alerts `rules` raise
#   prometheusServer (optional)
#                          where the rulers write the series `rules`
#                          record, through `out.remoteWriteUrl`
#
#   instances.logs = {
#     logs-bucket = {
#       package = packages.experimental.garage-bucket;
#       deps.accessKey = ref.logs.logs-bucket-key;
#     };
#     logs-bucket-key = { package = packages.secret; config = { ... }; };
#     loki = {
#       package = packages.experimental.loki-microservices;
#       config.bucketFrom = "2026-12-18";
#     };
#   };
#
# Choosing between this package and the loki package: both answer the
# `loki` alias and publish `kix.contracts.loki`, so a consumer written for
# one runs against the other. A cluster that offers both in
# `availablePackages` must name the one it means, as the build refuses
# a `loki` dependency that both answer. This package keeps query load
# apart from ingestion: a query that runs a querier out of memory stops
# that querier, and pushes carry on.
#
# The components, with their pods at availability `none` and above it:
#   gateway          Deployment   1, 2  nginx, routes Loki's HTTP API
#   distributor      Deployment   1, 2  takes pushes, sends each stream to
#                                       its ingesters
#   ingester         StatefulSet  1, 3  holds recent lines, writes chunks
#                                       and index to the bucket
#   querier          Deployment   1, 2  runs queries
#   query-frontend   Deployment   1, 2  splits queries and caches results
#   query-scheduler  Deployment   1, 2  queues queries for the queriers
#   index-gateway    StatefulSet  1, 2  serves the bucket's index
#   compactor        StatefulSet  1     compacts the index, applies
#                                       retention and delete requests
#   ruler            StatefulSet  1, 2  runs `rules`
#   pattern-ingester StatefulSet  1, 2  finds log patterns, with
#                                       `patternIngester.enabled` (off by
#                                       default, see Limits)
# Each count is the component's `replicas` option, and each component has
# its own `resources`. Kix derives the spread and a PodDisruptionBudget for
# every component with more than one pod.
#
# The ingester ring keeps each stream on 3 ingesters
# (`common.replication_factor`) when `ingester.replicas` is 3 or more, and
# on 1 otherwise. A push needs two of three, so one ingester can stop.
# With two ingesters each stream is on one of them, and while one stops,
# the pushes of its streams are refused until it is back. Each ingester keeps its write-ahead log on a claim of its own
# (`ingester.storage.size`), and flushes its chunks to the bucket as it
# stops (`ingester.wal.flush_on_shutdown`), within 120 seconds.
#
# The components find each other through memberlist gossip on port 7946,
# joining through the headless Service `<name>-memberlist`, which lists
# every component pod before it is ready, with `memberlist.rejoin_interval`
# set to 1m, as in the loki package. `memberlist.cluster_label` is
# `<namespace>/<name>/loki-microservices`, so pods of the loki package
# under the same instance name keep a ring of their own. Query
# frontends and queriers find the query schedulers through the scheduler
# ring, which Loki uses when no scheduler address is set. Queriers and
# rulers read the index through the index gateways in simple mode, at
# `dns+<name>-index-gateway-headless.<ns>.svc...:9095`, the headless Service of
# their pods.
#
# Delete requests: the compactor is one pod, so the delete-request store
# is one too. Queriers, query frontends, and rulers dial it at its gRPC
# Service `<name>-compactor-grpc` (`common.compactor_grpc_address`) to
# filter deleted lines, and the gateway sends `/loki/api/v1/delete` to its
# HTTP Service `<name>-compactor`. The delete API is on, as Loki
# sets it by default (`limits_config.deletion_mode` filter-and-delete).
#
# The compactor runs one pod (`availability.max = "none"` on its
# StatefulSet). Loki 3.7.11 keeps the delete requests in a store on the
# compactor's claim and copies it to the bucket every five minutes
# (pkg/compactor/deletion/delete_requests_db_boltdb.go). A second
# compactor would hold a second store that the first never reads.
# While the compactor is down, nothing compacts, retention waits, and
# delete requests are refused; pushes and queries go on.
#
# The gateway: an nginx Deployment from the nginx-unprivileged image, with
# the routes of upstream's chart (gateway.nix). `out.serviceUrl` and
# `out.pushUrl` are its Service, on port 3100. It reads the Services of
# the distributors, query frontends, compactor, and rulers from its config,
# so Kix derives its egress to each. Without `rules` no ruler runs, and
# the rules API answers 404.
#
# Tenants, rules, retention, and taking over a bucket work as in the loki
# package (its header), with these differences:
#   - Every schema period is in the bucket. The build refuses a period
#     with `object_store = "filesystem"`.
#   - Rule files are mounted on the rulers only. With more than one ruler,
#     the ruler ring shares the rule groups among them
#     (`ruler.enable_sharding`).
#   - The `bucket-guard` init container runs on the compactor and records
#     `bucketFrom` and `tenants.enabled` on its claim. It refuses a later
#     `bucketFrom` once the recorded day has begun, and any change of
#     `tenants.enabled`. Every other Loki workload requires the
#     compactor, so Kix applies none of them until the compactor's pods
#     are ready: a refused setting stops the deploy with the other
#     workloads unchanged. The config map they share is updated before
#     the compactor, though, so a pod of another component that restarts
#     before the deploy is fixed reads the refused setting.
#
# Network policy: Kix derives the flows that go through a Service: the
# gateway to the components above, query frontends to the querier Service
# (tail), queriers and rulers to the index gateways and the compactor,
# every component to the bucket and, from the one config every component
# reads, the ruler's Alertmanager and remote-write addresses. Each
# StatefulSet's pods reach each other. The rest goes by pod IP, to the
# address each pod registers in a ring (`common.instance_addr`): gossip
# between all components, and gRPC (9095) from distributors to ingesters
# and pattern ingesters, from queriers and rulers to ingesters, from
# queriers and query frontends to the query schedulers, and from queriers
# back to the query frontend that sent a query. The policy
# `<name>-ring` lets every component pod reach every other on 7946 and
# 9095, over the label `app.kubernetes.io/part-of: memberlist` that every
# component pod carries and the gateway does not. A bucket outside the
# cluster gets the policy `<name>-object-storage`, as in the loki package.
#
# `out`, the Loki contract (kix.contracts.loki):
#   out.serviceUrl  "http://<name>.<ns>.svc.<clusterDomain>:3100", the
#                   gateway
#   out.pushUrl     the same address
#   out.url { }     the same address, from the root Service
#   out.version     the Loki version `image.tag` names
#   out.tenants     { enabled; multiTenantQueries; }
#
# Escape hatches:
#   settings       Loki's `config.yaml` keys for every component, locked
#                  as the option's description says.
#   extraArgs      flags after the package's own, on every component.
#   env            container env of every component.
#   <component>.resources, partsOverlays, and each resource's `extra`.
#
# Monitoring, with metrics on and a prometheus dependency: a PodMonitor
# `<name>` over every component pod, and the alert rules alerts.nix
# lists (PrometheusRule `<name>-alerts`).
#
# Limits:
#   - One compactor (above).
#   - Every component reads the one config, so Kix derives the egress of
#     every address in it for every component: the bucket, the gossip
#     Service, and the ruler's Alertmanager and remote-write addresses.
#   - No zone-aware replication. At `zone` Kix puts one ingester in each
#     zone, and refuses fewer zones than ingesters unless the instance's
#     `replicasPerDomain` lets several share a zone. Two copies of a
#     stream can then be in one zone, and the build warns
#     (ingestersShareZones).
#   - The gateway reads its backends' addresses at start. A Service that
#     is deleted and created again gets a new address, and the gateway
#     needs a restart to see it.
#   - Without `rules`, no ruler runs.
#   - Bloom components are not run.
#   - The pattern ingesters are off by default. Loki 3.7.11 can start a
#     distributor whose pattern-ingester tee has no tenant configs, as the
#     two start in a random order (`PatternIngesterTee` does not depend on
#     `TenantConfigs` in pkg/loki/loki.go). That distributor then crashes
#     on its first push a pattern ingester accepts, and starts again. Seen
#     once in four distributor starts on kind. The process dies, so
#     LokiPanics, which counts recovered panics, does not see it.
#
# On kind (test cluster loki-microservices: three workers, default deny,
# Garage for the bucket, tenants and rules on), every component started
# within 80 seconds of its Services, and the health check passed through
# the gateway with three active ingesters seen from each. Resident memory
# after the tests: ingesters 108 to 116 MiB, pattern ingesters and
# queriers 66 to 81 MiB, every other component 57 to 66 MiB.
#   - A pod printed 6000 numbered lines, 20 a second, while one worker
#     with an ingester, a distributor, the compactor, and a ruler was
#     drained. A paged range query through the gateway read back all 6000,
#     with no number missing or repeated.
#   - The test rule's alert reached Alertmanager, and a ruler ran the
#     rule again within 80 seconds of the drain.
#   - A delete request sent to the gateway was answered 204. Queries
#     still returned the lines from some queriers for up to six minutes,
#     as each querier refreshes its copy of the delete requests every five
#     minutes. After that every query left them out, and the compactor
#     had marked the request processed.
#   - A tail through the gateway upgraded to a WebSocket (101) and
#     received a line pushed after it started.
#   - A query without X-Scope-OrgID was refused 401.
#   - With queriers limited to 160 MiB, range queries over 6000 lines of
#     30 KB killed both queriers for memory (six restarts each) and the
#     gateway answered 502. Pods meanwhile printed 3000 lines, then 3000
#     more, and every line of both was read back afterwards.
#
# Moving from the loki package, or back to it: both read the same bucket
# layout (the same config.nix), so an instance keeps its logs when only its
# `package` and storage options change. Keep the instance name, the bucket,
# `bucketFrom`, `settings.schema_config`, `tenants`, `retention`, and
# `rules`. `out.serviceUrl` and `out.pushUrl` stay the Service named after
# the instance, so consumers keep their settings and do not restart. The
# loki package must keep every schema period in the bucket, as it does
# with three pods.
#   1. Moving to the loki package with three pods turns the delete API off,
#      and lines that delete requests hid but the compactor did not delete
#      read back (below). List every tenant's requests, of any status,
#      with `GET /loki/api/v1/delete`, to send again after a move back.
#   2. Delete the old workloads, and wait for their pods to stop. From the
#      loki package:
#        kubectl -n <ns> delete statefulset/<name>
#      From this package:
#        kubectl -n <ns> delete deployment,statefulset \
#          -l app.kubernetes.io/instance=<name>,app.kubernetes.io/name=<name>
#      Then, for either:
#        kubectl -n <ns> wait --for=delete pod --timeout=180s \
#          -l app.kubernetes.io/instance=<name>,app.kubernetes.io/name=<name>
#      With `ingester.wal.flush_on_shutdown` (on with a bucket unless
#      `settings` turns it off), the ingesters flush to the bucket as they
#      stop, while the policies that let them reach it still exist. An
#      ingester still flushing at 120 seconds is killed, and what it had
#      not flushed stays on its claim. The Service `<name>` stays: each
#      package's selects only its own pods (here the gateway's), so it has
#      no endpoints until the deploy changes it, and loki-logs retries the
#      pushes it refuses. A loki instance last deployed by an older
#      version of that package has a Service that selects every pod of
#      the instance: deploy it once before the move.
#   3. Change `package` and the storage options, and `kix deploy --prune`,
#      which removes the old package's Services, PodDisruptionBudget,
#      monitor, and policies.
#   4. Check that the newest lines from before step 2 read back for each
#      tenant, then delete the old StatefulSets' claims with kubectl before
#      any later move: `data-<name>-<n>`, or `data-<name>-ingester-<n>`,
#      `-index-gateway-<n>`, `-compactor-0`, and `-ruler-<n>`. `kix gc`
#      never lists them. Every loki pod and this package's compactor keep
#      the delete requests in a store on their claim. Loki 3.7.11 opens that
#      store when the claim has one, reads the bucket's copy only when it
#      has none, and uploads its own over the bucket's within five minutes
#      and on stop (pkg/compactor/deletion/delete_requests_db_boltdb.go).
#      A claim kept until a move back would therefore replace the requests
#      sent since with old ones.
# From step 2 until the new pods are ready, Loki takes no logs, answers no
# queries, and evaluates no rules: 1.7 to 2.6 minutes on kind. The two
# packages cannot run side by side under one instance name, and the steps
# never start one while the other runs:
#   - The loki package's headless Service, PodDisruptionBudget, and
#     topology spread select every pod of the instance, by the labels both
#     packages put on all their pods: they follow its StatefulSet's
#     selector, which Kubernetes cannot change. Deployed over this
#     package, the loki package's pods stayed Pending, and the scheduler
#     named their spread, which counted this package's pods.
#   - With one memberlist label the two ingester rings merged: deployed
#     while the loki package's pods ran, this package's ingester ring held
#     loki-0 to loki-2. This package's label names it, and with it each
#     ingester ring held only its own package's pods.
# The rulers' write-ahead logs stay on the old claims: recorded samples not
# yet sent by remote write are lost. Each package checks a change of
# `bucketFrom` and `tenants.enabled` against what its claims recorded, and
# the new claims are empty, so nothing refuses a change of either during
# the move.
# Delete requests stay in the bucket. Queriers hide the lines of every
# stored request, processed or not (the boltdb store returns them all,
# delete_requests_store_boltdb.go), and the compactor deletes only lines
# that ingesters had flushed when it processes a request. A request
# processed after a `compactor.delete_request_cancel_period` (24h by
# default) longer than the ingesters hold lines (`ingester.max_chunk_age`,
# 2h) is applied in full. On the loki package with three pods the delete
# API answers 403 and queriers hide nothing, so other lines read back. On
# kind, with a cancel period of one minute, the lines of a request still
# `received` and of one processed while its lines were in the ingesters
# read back. After a move back to this package, the processed request's
# lines were hidden again. The request that had been `received` was marked
# processed, and its lines still read back 20 minutes later
# (housekeeping).
# On kind (test clusters loki-swap-kind-monolithic and
# loki-swap-kind-microservices: three workers, default deny, Garage, two
# tenants, a rule): four moves, two each way, with 3000 numbered lines per
# tenant pushed before each of the first three. After each move every
# line pushed so far read back for each tenant, none missing or repeated.
# Steps 2 and 3 took 1.7 to 2.6 minutes. Grafana's Loki data source
# stayed healthy without a restart, and the test rule's alert stayed active
# in Alertmanager. Then, on a new cluster: the loki package before its
# pods carried the label, an upgrade that added it (the pods restarted
# once), and a move each way with the steps above, keeping the Service
# `<name>`:
# while the deploy replaced the package, that Service had no endpoints,
# loki-logs retried the pushes it refused and dropped none, and all 8,393
# lines a pod printed throughout read back. Each move took 1.8 to 2.4
# minutes.
#
# Upgrades: a new package, so none yet.

{
  scope,
  lib,
  kix,
  availability,
}:
let
  name = scope.instanceName;
  release = "3.7.11";

  httpPort = 3100;
  grpcPort = 9095;
  dataPath = "/var/loki";
  configDir = "/etc/loki";
  runtimeDir = "/etc/loki-runtime";
  rulesDir = "/etc/loki-rules";

  inherit
    (import ../loki/config.nix {
      inherit
        scope
        lib
        kix
        httpPort
        dataPath
        ;
    })
    bucketOf
    mergeSettings
    ownedFlags
    ;
  tenants = import ../loki/tenants.nix { inherit lib kix; };
  rules = import ../loki/rules.nix { inherit lib kix; };
  ring = import ../loki/ring.nix { inherit lib; };
  gatewayConf = import ./gateway.nix { inherit lib; };

  # Every component pod carries this label, and the gateway's pods do not.
  # The memberlist Service, the ring policy, and the PodMonitor select it.
  ringLabel."app.kubernetes.io/part-of" = "memberlist";
  ringMembers = scope.selectorLabels // ringLabel;
  componentSelector = c: scope.selectorLabels // { "app.kubernetes.io/component" = c; };

  # Return the instance's config.yaml and what it is built from, for the
  # build and for alerts.nix.
  renderConfig =
    {
      config,
      s3Bucket,
      alertmanager,
      prometheusServer,
      memberlistService,
    }:
    let
      bucket =
        if config.bucketFrom == null then
          scope.fail {
            option = "bucketFrom";
            message = "bucketFrom is not set. Loki keeps every schema period in deps.s3Bucket, and bucketFrom is the day the first one starts.";
            fix = "Set bucketFrom (\"YYYY-MM-DD\", in UTC): any day up to the first deploy for a new instance, or the start of the first bucket period of the Loki that wrote the bucket.";
          }
        # Every period is in the bucket, so the loki package's filesystem
        # period before `bucketFrom` is left out.
        else
          bucketOf config s3Bucket // { keepsFilesystem = false; };
      ingesterReplicas = config.ingester.replicas;
      replicationFactor = if ingesterReplicas >= 3 then 3 else 1;
      rulesOn = config.rules != { };
      rulerSharded = rulesOn && config.ruler.replicas > 1;
      tenantParts = tenants.configFor {
        inherit config;
        runtimeFile = "${runtimeDir}/runtime.yaml";
      };
      ruleParts = rules.configFor {
        onBucket = true;
        inherit
          config
          dataPath
          rulesDir
          alertmanager
          prometheusServer
          ;
        inherit (tenants) validTenant;
      };
      componentParts = {
        settings = {
          # As in the loki package: Loki's default of 0 never rejoins a
          # peer marked dead, so after a network split a pod can stay alone
          # in its rings.
          memberlist.rejoin_interval = "1m";
          pattern_ingester.enabled = config.patternIngester.enabled;
          # Every index gateway serves every tenant, so the queriers reach
          # them through one headless Service.
          index_gateway.mode = "simple";
        }
        # Without sharding every ruler evaluates every rule, so each alert
        # is sent and each recorded series written once per ruler.
        // lib.optionalAttrs rulerSharded { ruler.enable_sharding = true; };
        locked =
          map (path: { inherit path; }) [
            # The Services, the ring policy, and the addresses above use
            # port 9095.
            [
              "server"
              "grpc_listen_port"
            ]
            [
              "index_gateway"
              "mode"
            ]
            [
              "common"
              "compactor_grpc_address"
            ]
            [
              "common"
              "compactor_address"
            ]
            [
              "frontend"
              "tail_proxy_url"
            ]
            [
              "frontend"
              "scheduler_address"
            ]
            [
              "frontend"
              "downstream_url"
            ]
            [
              "frontend_worker"
              "scheduler_address"
            ]
            [
              "frontend_worker"
              "frontend_address"
            ]
            [
              "storage_config"
              "tsdb_shipper"
              "index_gateway_client"
              "server_address"
            ]
          ]
          ++ [
            {
              path = [
                "pattern_ingester"
                "enabled"
              ];
              use = "patternIngester.enabled";
            }
          ]
          ++ lib.optional rulerSharded {
            path = [
              "ruler"
              "enable_sharding"
            ];
          };
      };
      merged = mergeSettings {
        inherit config bucket;
        ring =
          ring.ringFor {
            replicated = true;
            headlessService = memberlistService;
            # The loki package labels its ring `<namespace>/<name>`, and its
            # headless Service selects every pod of the instance. Under the
            # same instance name, such as while one package replaces the
            # other, its pods would otherwise join this ring.
            label = "${scope.namespaceName}/${name}/loki-microservices";
          }
          // {
            inherit replicationFactor;
          };
        parts = [
          tenantParts
          ruleParts
          componentParts
        ];
      };
      filesystemPeriods = builtins.filter (p: (p.object_store or null) == "filesystem") (
        merged.schema_config.configs or [ ]
      );
    in
    {
      inherit bucket replicationFactor rulesOn;
      merged =
        if filesystemPeriods != [ ] then
          scope.fail {
            option = "settings.schema_config.configs";
            message = "settings.schema_config.configs has periods with object_store = \"filesystem\": ${builtins.toJSON filesystemPeriods}. Each component runs in pods of its own, and the logs under such a period would be on one pod's claim, which the others cannot read.";
            fix = "Remove the filesystem periods. Every period must use deps.s3Bucket (object_store = \"s3\"), and one must start on bucketFrom. To move a loki instance that still has a filesystem period, wait until retention has emptied it and set its bucketFrom to 2024-04-01 or earlier first.";
          }
        else
          merged;
      inherit (tenantParts) runtime;
      ruleFiles = ruleParts.files;
      ruleFlags = ruleParts.flags;
    };
in
{
  meta = {
    name = "loki-microservices";
    warnings.ingestersShareZones.description = "at availability `zone` with more ingesters than zones, two copies of a stream can be in one zone, as Loki does not place them by zone";
    version = release;
    description = "Grafana Loki in microservices mode, each component a workload of its own, on an S3 bucket";
    owner = "platform";
    defaultAliases = [ "loki" ];
    # Upstream's Helm install page for Loki 3.7.11 says "Kubernetes 1.25 or
    # later" and states no newest version.
    k8s = {
      minVersion = "1.25";
      supported = {
        minVersion = "1.25";
        source = "the prerequisites on the Helm install page for Loki 3.7.11 (docs/sources/setup/install/helm/install-monolithic/_index.md at v3.7.11)";
      };
      reason = "loki-microservices ${release} requires Kubernetes 1.25 or later. Move the cluster to a supported Kubernetes version first";
    };
  };

  options = import ./options.nix {
    inherit
      lib
      kix
      release
      availability
      ;
  };

  deps.s3Bucket.assertions = kix.contracts.experimental.s3Bucket.assertions;

  # Kix puts one ingester in each zone, unless `replicasPerDomain` lets
  # more share one. The ring places a stream's three copies by token
  # alone, so with more ingesters than zones two copies can be in one
  # zone, and a zone outage then refuses that stream's pushes.
  warnings =
    { config, clusterConfig, ... }:
    let
      zones = builtins.length (clusterConfig.cluster.capabilities.availabilityZones or [ ]);
    in
    lib.optional (availability == "zone" && config.ingester.replicas > zones) {
      rule = "ingestersShareZones";
      option = "ingester.replicas";
      message = "ingester.replicas is ${toString config.ingester.replicas} at availability `zone`, but the cluster declares ${toString zones} zones, so at least one zone holds more than one ingester. Loki keeps each log stream on three ingesters, and this package does not make Loki put them in different zones, so two of them can be in one zone, and while that zone is down Loki refuses pushes for those streams.";
      fix = "Set ingester.replicas to a number from 3 to the number of zones, and remove any replicasPerDomain entry for this instance's ingester StatefulSet, so that each zone holds one ingester. With fewer than 3 zones, or to keep more ingesters, accept the risk for this instance with an entry for package.loki-microservices.ingestersShareZones in scorecard.exceptions.";
    };

  build = [
    (
      {
        self,
        config,
        scope,
        kix,
        clusterConfig,
        s3Bucket,
        storageClasses ? null,
        alertmanager ? null,
        prometheusServer ? null,
        ...
      }:
      let
        rendered = renderConfig {
          inherit
            config
            s3Bucket
            alertmanager
            prometheusServer
            ;
          memberlistService = self.memberlistService;
        };
        inherit (rendered) bucket ruleFiles rulesOn;
        mergedConfig = rendered.merged;
        multiTenantQueries = mergedConfig.querier.multi_tenant_queries_enabled or false;
        credentials = bucket.out.credentials;
        guardRuntime = kix.healthCheck.runtimes.python;
        patternOn = config.patternIngester.enabled;

        storageClassName =
          if config.storage.storageClassName != null then
            config.storage.storageClassName
          else if storageClasses != null then
            storageClasses.out.storageClassName
          else
            null;

        claimTemplate = size: {
          metadata.name = "data";
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            resources.requests.storage = toString size;
          }
          // lib.optionalAttrs (storageClassName != null) { inherit storageClassName; };
        };
        claimMount = {
          name = "data";
          mountPath = dataPath;
        };

        # The addresses components dial through a Service, as flags of the
        # components that dial them, so that Kix derives each flow for
        # those components alone.
        compactorAddress = "${self.compactorGrpcService.out.fqdn}:${toString grpcPort}";
        indexGatewayAddress = "dns+${self.indexGatewayService.out.fqdn}:${toString grpcPort}";
        querierUrl = self.querierService.out.url { port = httpPort; };
        dials = {
          compactor = [
            "querier"
            "query-frontend"
            "ruler"
          ];
          indexGateway = [
            "querier"
            "ruler"
          ];
          tail = [ "query-frontend" ];
        };
        addressArgs = component: [
          {
            flags = lib.optional (builtins.elem component dials.compactor) "-common.compactor-grpc-address=${compactorAddress}";
            names = [
              "-common.compactor-grpc-address"
              "-common.compactor-address"
            ];
            from = "the compactor's Service, which holds the delete requests";
          }
          {
            flags = lib.optional (builtins.elem component dials.indexGateway) "-tsdb.shipper.index-gateway-client.server-address=${indexGatewayAddress}";
            names = [ "-tsdb.shipper.index-gateway-client.server-address" ];
            from = "the index gateways' headless Service";
          }
          {
            flags = lib.optional (builtins.elem component dials.tail) "-frontend.tail-proxy-url=${querierUrl}";
            names = [ "-frontend.tail-proxy-url" ];
            from = "the queriers' Service, to which the query frontends pass tail requests";
          }
          {
            names = [
              "-frontend.scheduler-address"
              "-frontend.downstream-url"
              "-querier.scheduler-address"
              "-querier.frontend-address"
            ];
            reason = "query frontends and queriers find the query schedulers through the scheduler ring, which Loki uses only while none of these is set.";
          }
          {
            names = [ "-server.grpc-listen-port" ];
            reason = "it overrides server.grpc_listen_port, the port of the package's Services, ring policy, and component addresses.";
          }
          {
            names = [ "-index-gateway.mode" ];
            reason = "the queriers and rulers reach the index gateways in simple mode, through their headless Service.";
          }
          {
            names = [
              "-memberlist.join"
              "-memberlist.bind-port"
              "-memberlist.cluster-label"
            ];
            reason = "it overrides the memberlist settings through which the components find each other.";
          }
          {
            names = [ "-pattern-ingester.enabled" ];
            from = "patternIngester.enabled";
          }
          {
            names = [ "-ruler.enable-sharding" ];
            reason = "it overrides ruler.enable_sharding, which this package sets so each rule group runs on one ruler.";
          }
        ];

        # Loki parses flags with Go's flag package (pkg/util/cfg/flag.go
        # upstream).
        argsOf =
          component:
          kix.mergeArgs {
            inherit scope;
            parser = "go";
            option = "extraArgs";
            args = [
              {
                flags = [ "-target=${component}" ];
                reason = "this package runs each Loki component in workloads of its own.";
              }
              {
                flags = [ "-config.file=${configDir}/config.yaml" ];
                from = "the settings option, which builds config.yaml";
                fix = "Remove it from extraArgs and configure Loki in settings instead.";
              }
              {
                flags = [ "-config.expand-env=true" ];
                reason = "Loki must expand environment variables referenced in settings.";
              }
            ]
            ++ ownedFlags {
              onBucket = true;
              overridesOn = config.tenants.overrides != { };
            }
            ++ rendered.ruleFlags
            ++ addressArgs component;
          } config.extraArgs;

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            owned = [
              {
                vars.POD_IP.valueFrom.fieldRef.fieldPath = "status.podIP";
                from = "the pod's IP, which Loki registers in its rings (common.instance_addr)";
              }
              {
                vars = {
                  AWS_ACCESS_KEY_ID = credentials.out.keyRef "accessKeyId";
                  AWS_SECRET_ACCESS_KEY = credentials.out.keyRef "secretAccessKey";
                };
                # Loki's S3 client sends a session token from the
                # environment with the key above, and the store then
                # refuses the key.
                names = [ "AWS_SESSION_TOKEN" ];
                from = "the Secret provided by deps.s3Bucket";
              }
              {
                names = [
                  "AWS_PROFILE"
                  "AWS_CONFIG_FILE"
                  "AWS_SHARED_CREDENTIALS_FILE"
                ];
                reason = "Loki must use the S3 credentials from deps.s3Bucket rather than external AWS profile or credential files.";
              }
            ];
          } config.env
        );

        securityContext = {
          allowPrivilegeEscalation = false;
          readOnlyRootFilesystem = true;
          capabilities.drop = [ "ALL" ];
        };

        # Return the workload arguments of one Loki component, for
        # scope.mkDeployment or scope.mkStatefulSet. `component` is Loki's
        # target name, which also names the workload, its container, and
        # its `app.kubernetes.io/component` label. With `claim` (a size),
        # its pods keep `dataPath` on a claim each; without, on an emptyDir.
        lokiWorkload =
          {
            component,
            replicas,
            resources,
            claim ? null,
            headlessService ? null,
            gracePeriod ? 30,
            annotations ? { },
            initContainers ? [ ],
            extraMounts ? [ ],
            ceiling ? null,
          }:
          {
            name = "${name}-${component}";
            labels = componentSelector component;
            # The compactor's bucket guard refuses a later `bucketFrom`, so
            # the other components roll out only once it has let the
            # compactor start.
            requires =
              lib.optional (self.storeEgress != null) self.storeEgress
              ++ lib.optional (component != "compactor") self.compactor;
            spec = {
              inherit replicas;
              selector.matchLabels = componentSelector component;
              template = {
                metadata = {
                  labels = ringLabel;
                  annotations = {
                    "checksum/config" = self.configMap.out.contentHash;
                  }
                  // lib.optionalAttrs (credentials.out ? contentHash) {
                    "checksum/s3-credentials" = credentials.out.contentHash;
                  }
                  // annotations;
                };
                spec = {
                  serviceAccount = self.serviceAccount;
                  automountServiceAccountToken = false;
                  terminationGracePeriodSeconds = gracePeriod;
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 10001;
                    runAsGroup = 10001;
                    fsGroup = 10001;
                    fsGroupChangePolicy = "OnRootMismatch";
                    seccompProfile.type = "RuntimeDefault";
                  };
                  ${if initContainers != [ ] then "initContainers" else null} = initContainers;
                  containers = [
                    {
                      name = component;
                      image = kix.image.ref config.image;
                      imagePullPolicy = config.image.pullPolicy;
                      args = argsOf component;
                      inherit env resources securityContext;
                      ports = [
                        (kix.port "http" httpPort)
                        (kix.port "grpc" grpcPort)
                      ];
                      readinessProbe = {
                        httpGet = {
                          path = "/ready";
                          port = "http";
                        };
                        initialDelaySeconds = 15;
                        periodSeconds = 10;
                      };
                      # An ingester answers 503 on /ready while it replays its
                      # write-ahead log, which can take minutes, so liveness
                      # only asks whether the port is open.
                      livenessProbe = {
                        tcpSocket.port = "http";
                        periodSeconds = 20;
                        failureThreshold = 6;
                      };
                      ${if claim != null then "volumeMounts" else null} = [ claimMount ];
                    }
                  ];
                };
              };
            }
            // lib.optionalAttrs (headlessService != null) {
              inherit headlessService;
              # The pods find each other through the memberlist Service,
              # which lists them before they are ready, so they start
              # together.
              podManagementPolicy = "Parallel";
            }
            // lib.optionalAttrs (claim != null) {
              volumeClaimTemplates = [ (claimTemplate claim) ];
            };
          }
          // lib.optionalAttrs (ceiling != null) { availability = ceiling; }
          |> kix.withMountsOn component (
            lib.optional (claim == null) self.dataMount
            ++ [
              self.configMount
              self.tmpMount
            ]
            ++ lib.optional (self.runtimeMount != null) self.runtimeMount
            ++ extraMounts
          );

        # A Service over one component's pods. A headless one governs a
        # StatefulSet's pods and takes the container ports from the
        # workload, since naming a port would read the StatefulSet, which
        # reads its governing Service. A ClusterIP one carries the ports
        # its callers dial, `http` and, with `grpc`, `grpc`.
        componentService =
          workload:
          {
            component,
            headless ? false,
            # The one port of a ClusterIP Service: "http", or "grpc" for a
            # Service named `<component>-grpc`.
            port ? "http",
          }:
          let
            suffix = if headless then "-headless" else lib.optionalString (port == "grpc") "-grpc";
          in
          workload
          |> kix.service.fromWorkload (
            {
              name = "${name}-${component}${suffix}";
              labels."app.kubernetes.io/component" = "${component}${suffix}";
            }
            // (
              if headless then
                { spec.clusterIP = "None"; }
              else
                {
                  ports = [
                    {
                      name = port;
                      port = if port == "grpc" then grpcPort else httpPort;
                      targetPort = port;
                    }
                  ];
                }
            )
          )
          |> scope.mkResource;

        storeWorldPort =
          let
            url = bucket.out.url;
            parsed = kix.endpoints.parseUrl url;
          in
          if !kix.endpoints.isClusterHost clusterConfig.clusterDomain parsed.host then
            parsed.port
          else if builtins.hasContext url || !kix.endpoints.egressEnforced scope then
            null
          else
            scope.fail {
              dependency = "s3Bucket";
              message = "deps.s3Bucket has url \"${url}\", a host inside the cluster that no Kix instance provides. This cluster blocks outgoing traffic that no network policy allows, and Kix cannot write a policy for a host it does not run.";
              fix = "Connect deps.s3Bucket to an in-cluster bucket instance managed by Kix (such as garage-bucket), or point kix.mkImport's out.url at an S3 endpoint outside the cluster.";
            };

        netpol = scope.networkPolicyEnforcer.netpol;
        ringPorts =
          map
            (port: {
              inherit port;
              protocol = "TCP";
            })
            [
              grpcPort
              ring.gossipPort
            ];
      in
      {
        configMap = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-config";
          data."config.yaml" = builtins.toJSON mergedConfig;
        };
        configMount = kix.mount.configMap self.configMap {
          name = "config";
          mountPath = configDir;
          readOnly = true;
        };
        # Loki rereads this file every `runtime_config.period` (10s), so a
        # change needs no restart and the pod templates carry no checksum
        # of it.
        runtimeConfigMap =
          if rendered.runtime == null then
            null
          else
            scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "${name}-runtime";
              data."runtime.yaml" = builtins.toJSON rendered.runtime;
            };
        runtimeMount =
          if rendered.runtime == null then
            null
          else
            kix.mount.configMap self.runtimeConfigMap {
              name = "runtime";
              mountPath = runtimeDir;
              readOnly = true;
            };
        # One ConfigMap of rule files per tenant, mounted on the rulers. The
        # keys carry a prefix, because the library drops a part named
        # `root` or `meta`.
        rulesConfigMaps = lib.mapAttrs' (
          tenant: files:
          lib.nameValuePair "rules-${tenant}" (
            scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "${name}-rules-${tenant}";
              data = files;
            }
          )
        ) ruleFiles;
        rulesMounts = lib.mapAttrsToList (
          tenant: _:
          kix.mount.configMap self.rulesConfigMaps."rules-${tenant}" {
            name = "rules-${tenant}";
            mountPath = "${rulesDir}/${tenant}";
            readOnly = true;
          }
        ) ruleFiles;
        dataMount = kix.mount.emptyDir {
          name = "data";
          mountPath = dataPath;
        };
        tmpMount = kix.mount.emptyDir {
          name = "tmp";
          mountPath = "/tmp";
          sizeLimit = "256Mi";
        };

        guardScript = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-bucket-guard";
          data."bucket-guard.py" = builtins.readFile ../loki/bucket-guard.py;
        };
        guardScriptMount = kix.mount.configMap self.guardScript {
          name = "bucket-guard";
          mountPath = "/bucket-guard";
          readOnly = true;
        };

        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
          extra.automountServiceAccountToken = false;
        };

        # Every component joins memberlist through this Service, which lists
        # each component pod before it is ready. Its selector is the labels
        # all component pods share: no one workload builds them, and the
        # config every workload mounts names this Service.
        memberlistService = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "${name}-memberlist";
          labels."app.kubernetes.io/component" = "memberlist";
          spec = {
            clusterIP = "None";
            publishNotReadyAddresses = true;
            selector = ringMembers;
            ports = [
              {
                name = "gossip";
                port = ring.gossipPort;
                targetPort = ring.gossipPort;
                protocol = "TCP";
              }
            ];
          };
          accept = [
            {
              rule = "architecture.serviceSelectorFromWorkload";
              reason = "The Service selects the pods of every Loki component, which no one workload builds, and every component's config names it as the memberlist join address.";
            }
          ];
        };

        # Gossip, and gRPC to the address each pod registers in a ring.
        ringPolicy = kix.operandPolicy {
          inherit scope;
          name = "${name}-ring";
          operandOf = null;
          selector = ringMembers;
          ingress = [
            (netpol.mkCallerIngressRule {
              callerSelector = ringMembers;
              callerNamespace = scope.namespaceName;
              ports = ringPorts;
            })
          ];
          egress = [
            (netpol.mkServiceEgressRule {
              selector = ringMembers;
              namespace = scope.namespaceName;
              sourceNamespace = scope.namespaceName;
              ports = ringPorts;
            })
          ];
        };

        storeEgress =
          if storeWorldPort == null then
            null
          else
            kix.operandPolicy {
              inherit scope;
              name = "${name}-object-storage";
              operandOf = null;
              selector = ringMembers;
              egress =
                (netpol.translateIntentRules {
                  intents.store.egress = [
                    {
                      to = "world";
                      ports = [
                        {
                          port = storeWorldPort;
                          protocol = "TCP";
                        }
                      ];
                    }
                  ];
                }).egressRules;
            };

        distributor =
          lokiWorkload {
            component = "distributor";
            inherit (config.distributor) replicas resources;
          }
          |> scope.mkDeployment;
        distributorService = componentService self.distributor {
          component = "distributor";
        };

        # Each ingester flushes its chunks to the bucket as it stops, and
        # the 120 seconds leave that and the next pod's start inside the
        # 180 seconds a deploy waits for a workload.
        ingester =
          lokiWorkload {
            component = "ingester";
            inherit (config.ingester) replicas resources;
            claim = config.ingester.storage.size;
            headlessService = self.ingesterService;
            gracePeriod = 120;
          }
          |> scope.mkStatefulSet;
        # The health check reads every ingester's metrics through it.
        ingesterService = componentService self.ingester {
          component = "ingester";
          headless = true;
        };

        querier =
          lokiWorkload {
            component = "querier";
            inherit (config.querier) replicas resources;
          }
          |> scope.mkDeployment;
        querierService = componentService self.querier {
          component = "querier";
        };

        queryFrontend =
          lokiWorkload {
            component = "query-frontend";
            inherit (config.queryFrontend) replicas resources;
          }
          |> scope.mkDeployment;
        queryFrontendService = componentService self.queryFrontend {
          component = "query-frontend";
        };

        queryScheduler =
          lokiWorkload {
            component = "query-scheduler";
            inherit (config.queryScheduler) replicas resources;
          }
          |> scope.mkDeployment;

        indexGateway =
          lokiWorkload {
            component = "index-gateway";
            inherit (config.indexGateway) replicas resources;
            claim = config.indexGateway.storage.size;
            headlessService = self.indexGatewayService;
          }
          |> scope.mkStatefulSet;
        indexGatewayService = componentService self.indexGateway {
          component = "index-gateway";
          headless = true;
        };

        compactor =
          lokiWorkload {
            component = "compactor";
            replicas = 1;
            inherit (config.compactor) resources;
            claim = config.compactor.storage.size;
            headlessService = self.compactorHeadless;
            annotations."checksum/bucket-guard" = self.guardScript.out.contentHash;
            ceiling = {
              max = "none";
              reason = "Loki ${release} keeps delete requests in a store on the compactor's claim, and a second compactor would keep a second store that the first never reads.";
            };
            initContainers = lib.singleton {
              name = "bucket-guard";
              image = kix.image.ref config.bucketGuard.image;
              imagePullPolicy = config.bucketGuard.image.pullPolicy;
              command = guardRuntime.interpreter ++ [
                "-I"
                "/bucket-guard/bucket-guard.py"
              ];
              env = kix.mkEnvVars (
                guardRuntime.env
                // {
                  BUCKET_FROM = bucket.from;
                  DATA_DIR = dataPath;
                  MARKER_FILE = "${dataPath}/bucket-from";
                  NO_FILESYSTEM_PERIOD = "1";
                  TENANTS_ENABLED = lib.boolToString config.tenants.enabled;
                  TENANTS_FILE = "${dataPath}/tenants-enabled";
                }
              );
              resources = {
                requests = {
                  cpu = "10m";
                  memory = "32Mi";
                };
                limits = {
                  cpu = "100m";
                  memory = "64Mi";
                };
              };
              inherit securityContext;
              volumeMounts = [ claimMount ];
            };
          }
          |> kix.withMountsOn "bucket-guard" [ self.guardScriptMount ]
          |> scope.mkStatefulSet;
        compactorHeadless = componentService self.compactor {
          component = "compactor";
          headless = true;
        };
        # The addresses of the delete requests, whose ClusterIPs stay when
        # the pod is replaced: HTTP for the gateway, and gRPC for the
        # queriers, query frontends, and rulers. Two Services, so that each
        # caller is let through to its own port only.
        compactorService = componentService self.compactor {
          component = "compactor";
        };
        compactorGrpcService = componentService self.compactor {
          component = "compactor";
          port = "grpc";
        };

        ruler =
          if !rulesOn then
            null
          else
            lokiWorkload {
              component = "ruler";
              inherit (config.ruler) replicas resources;
              claim = config.ruler.storage.size;
              headlessService = self.rulerHeadless;
              extraMounts = self.rulesMounts;
            }
            |> scope.mkStatefulSet;
        rulerHeadless =
          if !rulesOn then
            null
          else
            componentService self.ruler {
              component = "ruler";
              headless = true;
            };
        # The gateway's address of the rules API.
        rulerService = if !rulesOn then null else componentService self.ruler { component = "ruler"; };

        patternIngester =
          if !patternOn then
            null
          else
            lokiWorkload {
              component = "pattern-ingester";
              inherit (config.patternIngester) replicas resources;
              headlessService = self.patternIngesterService;
            }
            |> scope.mkStatefulSet;
        patternIngesterService =
          if !patternOn then
            null
          else
            componentService self.patternIngester {
              component = "pattern-ingester";
              headless = true;
            };

        gatewayConfig = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-gateway";
          data."nginx.conf" = gatewayConf {
            port = httpPort;
            distributor = "${self.distributorService.out.fqdn}:${toString httpPort}";
            queryFrontend = "${self.queryFrontendService.out.fqdn}:${toString httpPort}";
            compactor = "${self.compactorService.out.fqdn}:${toString httpPort}";
            ruler = if rulesOn then "${self.rulerService.out.fqdn}:${toString httpPort}" else null;
          };
        };
        gatewayConfigMount = kix.mount.configMap self.gatewayConfig {
          name = "config";
          mountPath = "/etc/loki-gateway";
          readOnly = true;
        };

        gateway =
          {
            name = "${name}-gateway";
            labels = componentSelector "gateway";
            spec = {
              inherit (config.gateway) replicas;
              selector.matchLabels = componentSelector "gateway";
              # nginx reads its config only at start.
              template.metadata.annotations."checksum/config" = self.gatewayConfig.out.contentHash;
              template.spec = {
                serviceAccount = self.serviceAccount;
                automountServiceAccountToken = false;
                # nginx drains open connections on SIGQUIT, the image's stop
                # signal, and the Kubernetes default bounds that wait.
                terminationGracePeriodSeconds = 30;
                securityContext = {
                  runAsNonRoot = true;
                  # The nginx-unprivileged image's user.
                  runAsUser = 101;
                  runAsGroup = 101;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  {
                    name = "gateway";
                    image = kix.image.ref config.gateway.image;
                    imagePullPolicy = config.gateway.image.pullPolicy;
                    # The image's entrypoint writes templates into
                    # /etc/nginx; nginx itself needs only this file.
                    command = [
                      "nginx"
                      "-c"
                      "/etc/loki-gateway/nginx.conf"
                      "-g"
                      "daemon off;"
                    ];
                    inherit (config.gateway) resources;
                    inherit securityContext;
                    ports = [ (kix.port "http" httpPort) ];
                    readinessProbe = {
                      httpGet = {
                        path = "/";
                        port = "http";
                      };
                      periodSeconds = 10;
                    };
                    livenessProbe = {
                      httpGet = {
                        path = "/";
                        port = "http";
                      };
                      periodSeconds = 20;
                      failureThreshold = 3;
                    };
                  }
                ];
              };
            };
          }
          |> kix.withMountsOn "gateway" [
            self.gatewayConfigMount
            self.tmpMount
          ]
          |> scope.mkDeployment;

        service =
          self.gateway
          |> kix.service.fromWorkload {
            inherit name;
            labels."app.kubernetes.io/component" = "gateway";
          }
          |> scope.mkResource;

        root = {
          resource = self.service;
          # The gateway reaches these only through the rings, so nothing in
          # its config waits for them.
          requires = [
            self.ingester
            self.queryScheduler
          ]
          ++ lib.optional patternOn self.patternIngester;
          out = kix.contracts.loki.check scope {
            serviceUrl = self.service.out.url { };
            pushUrl = self.service.out.url { };
            version = kix.image.version config.image;
            tenants = {
              inherit (config.tenants) enabled;
              multiTenantQueries =
                if builtins.isBool multiTenantQueries then
                  multiTenantQueries
                else
                  scope.fail {
                    option = "settings.querier.multi_tenant_queries_enabled";
                    message = "settings.querier.multi_tenant_queries_enabled must be a boolean (true or false), got ${builtins.toJSON multiTenantQueries}.";
                    fix = "Set settings.querier.multi_tenant_queries_enabled to true or false, or remove it to keep the default (false).";
                  };
            };
          };
        };
      }
    )

    (import ./alerts.nix {
      inherit
        kix
        name
        renderConfig
        ringMembers
        ;
    })

    (kix.healthCheck {
      env =
        { self, config, ... }:
        {
          LOKI_URL = self.root.out.serviceUrl;
        }
        # Any tenant answers the probe's queries.
        // lib.optionalAttrs config.tenants.enabled {
          LOKI_TENANT = "health-check";
        }
        # The probe asks every ingester how many ingesters its ring holds:
        # one cut off from the others answers /ready but takes no push.
        // lib.optionalAttrs (config.ingester.replicas > 1) {
          LOKI_PODS_URL = "http://${self.ingesterService.out.fqdn}:${toString httpPort}";
          LOKI_REPLICAS = toString config.ingester.replicas;
        };
      script = builtins.readFile ../loki/health-check.py;
    })
  ];
}
