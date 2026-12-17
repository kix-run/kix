# garage: Garage, an S3-compatible object store, as one StatefulSet on the
# official image.
#
# Installs the StatefulSet with two volumes per pod (metadata and data), an
# S3 Service on port 3900, an admin Service on port 3903 (the admin API and
# /metrics), a headless Service that governs the pods and carries the admin
# port, a ConfigMap holding garage.toml, the GarageNode definition with a
# Role that lets the pods publish and read GarageNode objects, and a Job
# that assigns the cluster layout, with its own ServiceAccount, a Role that
# reads pods, and a ClusterRole that reads nodes. Buckets and access keys
# come from garage-bucket instances, one per consumer; an application
# depends on its garage-bucket, never on this package.
#
# Dependencies:
#   rpcSecret (required)      a `secret` or `secret-ref` in this namespace with
#                             the key `secret`: 32 random bytes as 64 hex
#                             characters (`openssl rand -hex 32`). Every node
#                             uses it to authenticate the others on the RPC
#                             port.
#   adminToken (required)     a `secret` or `secret-ref` in this namespace with
#                             the key `token`, the bearer token of the admin
#                             API. The layout Job and every garage-bucket Job
#                             log in with it.
#   storageClasses (optional) the class of the volumes whose
#                             `storage.*.storageClassName` is null.
#   prometheus (optional)     a ServiceMonitor on the admin Service's
#                             /metrics, and the alerts below.
#
# Minimal instance:
#
#   instances.storage = {
#     garage.package = packages.experimental.garage;
#     garage-rpc = {
#       package = packages.secret;
#       aliases = [ "rpcSecret" ];
#       config = { source = ./secrets/garage-rpc.sops.yaml; keys = [ "secret" ]; };
#     };
#     garage-admin = {
#       package = packages.secret;
#       aliases = [ "adminToken" ];
#       config = { source = ./secrets/garage-admin.sops.yaml; keys = [ "token" ]; };
#     };
#   };
#
# One instance per cluster (`conflictsWith`): Kix renders the cluster-wide
# GarageNode definition, and a second instance would render it again. A
# garage-bucket in any namespace finds the instance by its alias.
#
# Replicas and replication: `replicas` is 3 at every availability level,
# since the replication factor follows it and Garage refuses to start when
# the factor changes under data, so a level set elsewhere must not change
# it. One pod, with `replication_factor = 1`, is an explicit `replicas = 1`.
# Three or more run with `replication_factor = 3`,
# the factor upstream supports (`replication_factor` in
# src/util/config.rs), so every object is stored on three pods and the
# cluster reads and writes while one is down. Two is refused: with
# `replication_factor = 2` a write needs both copies
# (src/rpc/replication_mode.rs), so losing either pod stops writes. The
# pods start in parallel and spread across nodes or zones by the level.
# Garage itself keeps the copies apart by zone (see Layout).
#
# Discovery: Garage's own Kubernetes discovery (src/rpc/kubernetes.rs). Each
# pod writes a GarageNode object named after its node ID, holding its pod
# address, and connects to the addresses in the others. A restarted pod gets
# a new address and publishes it, so peers find each other again after any
# restart, all pods at once included. Kix renders the definition, so the
# pods run with `skip_crd = true` and need no cluster-wide permission: the
# Role grants get, list, create, and update on garagenodes in this
# namespace, the calls `publish_kubernetes_node` and `get_kubernetes_nodes`
# make. The objects are written by Garage, not Kix, so they stay after the
# instance is removed; delete them with `kubectl delete garagenodes -n
# <namespace> -l garage.deuxfleurs.fr/service=<instance>`.
#
# Layout: Garage serves nothing until each node has a role in the cluster
# layout. The `<instance>-layout` Job does that through the admin API after
# the pods are ready (layout.py). Every pod gets its Kubernetes node's zone
# (the `cluster.topology.zoneKey` label, `topology.kubernetes.io/zone` by
# default) as its Garage zone, or the node's name when the node has no zone
# label, and the data volume's size as its capacity. Nodes that are no
# longer pods lose their role. Garage puts the three copies of each
# partition in three zones when there are three, so the copies sit in
# different failure domains at any pod count. To read a pod's node and the
# node's labels, the Job has a Role that may get and list pods in this
# namespace, and a ClusterRole that may only get nodes: the one cluster-wide
# grant in the package, a read of node labels with nothing sensitive in it.
# A pod that moves to another node keeps its old zone until the Job runs
# again. Every admin call goes to pod 0 through the headless Service, since
# staged layout changes reach the other pods only by gossip
# (src/rpc/layout/manager.rs), and the Job reads the layout back after
# applying it. The deploy reruns the Job when
# `replicas` or the data volume's size changes, and every consumer waits for
# it. Scaling up adds roles and Garage moves data to the new pods. Scaling
# down deletes the last pods first, then the Job removes their roles and
# Garage copies their data from the copies left. A deleted pod never
# acknowledges the new layout, which would keep the old one live, so once
# Garage sees it down the Job acknowledges for it (`garage layout
# skip-dead-nodes` without `--allow-missing-data`, which still waits for the
# pods left to copy every partition). The Job refuses to remove more nodes
# at once than the replication factor less its write quorum, one at factor
# 3, since removing two can leave a partition without a write quorum
# (src/rpc/replication_mode.rs), so scale down by one pod per deploy. When a pod comes back with an empty metadata
# volume it has a new node ID, which the Job takes in at the next run that
# changes its inputs: delete the Job (`kubectl delete job -n <namespace>
# <instance>-layout`) and deploy again.
#
# Configuration: garage.toml, rendered from the package's keys with
# `settings` merged over them; null removes a key. The package's keys put
# metadata on /var/lib/garage/meta and data on /var/lib/garage/data, take a
# metadata snapshot every 6 hours (`metadata_auto_snapshot_interval`, which
# upstream recommends against LMDB corruption, doc/book/reference-manual/
# known-issues.md) into the metadata volume, where Garage keeps the two
# newest (src/model/snapshot.rs), so the volume holds about three times the
# metadata; the 5Gi default leaves room for that. They also set the S3
# region to
# "garage". `settings.s3_api.s3_region` changes the region, and `out.region`
# follows it. The RPC secret and the admin token reach the server as the
# environment variables GARAGE_RPC_SECRET and GARAGE_ADMIN_TOKEN
# (src/garage/secrets.rs), so neither lands in the ConfigMap.
#
# Health: the probes open the S3 port. Garage's /health reports the whole
# cluster, not the pod, so as a readiness probe it would hold back every pod
# while one is down. The layout Job waits for /health to answer 200 (every
# partition has a quorum) before the deploy goes on.
#
# Alerts, scoped to the admin Service's series:
#   GarageMetricsAbsent (critical)   no pod has reported cluster metrics for
#                                    5 minutes, so every pod may be down.
#   GarageUnavailable (critical)     a pod reports partitions without a
#                                    quorum (`cluster_available`), so some
#                                    reads and writes fail.
#   GarageNodeDisconnected (warning) a pod reports a storage node of the
#                                    layout disconnected for 15 minutes
#                                    (`cluster_healthy`); one more lost pod
#                                    stops reads and writes.
#   GarageResyncErrors (critical)    a pod has blocks it could not copy from
#                                    the other pods for an hour
#                                    (`block_resync_errored_blocks`), which
#                                    upstream says means data is likely lost
#                                    (doc/book/reference-manual/monitoring.md).
# Left to the kube-prometheus rules: some pods down (TargetDown), crash
# loops, pods not ready, and the volumes filling
# (KubePersistentVolumeFillingUp, which needs CSI volume stats). /metrics takes no token, as upstream's default
# (`metrics_require_token = false`); it serves cluster health and request
# counts, and network policy admits only the pods that read the admin
# Service.
#
# Network policy: a consumer that reads `out.url` or `out.host` gets the S3
# port, and one that reads `out.adminUrl` gets the admin port; each comes
# from its own Service. The instance's pods reach each other on every port,
# which covers the RPC port, 3901. The layout Job reaches the admin port of
# every pod through the headless Service. The pods and the layout Job reach
# the API server through their roles.
#
# `out`:
#   out.url, out.host, out.port   the S3 endpoint, http://<host>:3900.
#   out.region                    the S3 region, "garage" by default.
#   out.adminUrl                  the admin API, http://<admin host>:3903.
#   out.adminToken                the adminToken secret, for a Job in this
#                                 namespace (garage-bucket's).
#   out.replicationFactor         1 or 3.
#   out.version                   the Garage version `image.tag` names.
#
# Escape hatches: `settings` (garage.toml keys, refusing those the package
# writes: metadata_dir, data_dir, replication_factor, the RPC and admin
# listen addresses and secrets, the metrics token, and
# kubernetes_discovery), `env` on the garage container, refusing the
# variables the package sets or that would override what it sets
# (GARAGE_CONFIG_FILE, GARAGE_RPC_SECRET, GARAGE_ADMIN_TOKEN,
# GARAGE_METRICS_TOKEN, and their _FILE forms), and the instance's
# `partsOverlays`.
#
# Limits:
#   - Garage refuses to start on metadata written with another
#     replication factor (src/rpc/layout/manager.rs). Moving an instance
#     that holds data between one pod and three or more pods changes the
#     factor, and the pods then crash. The package cannot see the running instance, so the build does
#     not refuse it. Copy the buckets to a new instance instead (rclone).
#   - Scaling down deletes the pods before the Job removes their roles, so
#     their copies are gone at once and the pods left copy the data again.
#     It leaves the removed pods' volume claims; a later scale up reuses
#     them.
#   - The data volume's size is the capacity every role gets, so the volumes
#     of all pods are the same size. Kubernetes does not resize a
#     StatefulSet's volume claims, so a new `storage.data.size` changes the
#     capacity Garage plans with and not the volumes.
#   - No web endpoint (`s3_web`), K2V API, or TLS. The S3 and admin ports
#     serve plain HTTP inside the cluster.
#   - Garage supports no conditional writes or object locking
#     (known-issues.md); a consumer that needs `If-None-Match` does not work.

{
  scope,
  lib,
  kix,
}:

let
  release = "v2.6.0";

  name = scope.instanceName;

  ports = {
    s3 = 3900;
    rpc = 3901;
    admin = 3903;
  };

  configDir = "/etc/garage";
  metadataDir = "/var/lib/garage/meta";
  dataDir = "/var/lib/garage/data";

  # Render garage.toml. Top-level attrsets become tables; an attrset inside
  # a table becomes an inline table. JSON strings are valid TOML basic
  # strings.
  toml =
    let
      key = k: if builtins.match "[A-Za-z0-9_-]+" k != null then k else builtins.toJSON k;
      value =
        v:
        if builtins.isBool v then
          lib.boolToString v
        else if builtins.isInt v || builtins.isFloat v then
          toString v
        else if builtins.isList v then
          "[ ${lib.concatMapStringsSep ", " value v} ]"
        else if builtins.isAttrs v then
          "{ ${lib.concatStringsSep ", " (lib.mapAttrsToList (k: x: "${key k} = ${value x}") v)} }"
        else
          builtins.toJSON v;
      pairs = lib.concatMapAttrsStringSep "" (k: v: "${key k} = ${value v}\n");
    in
    conf:
    pairs (lib.filterAttrs (_: v: !builtins.isAttrs v) conf)
    + lib.concatMapAttrsStringSep "" (t: body: "\n[${key t}]\n${pairs body}") (
      lib.filterAttrs (_: builtins.isAttrs) conf
    );

  # The garage.toml paths the package sets, which `settings` may not.
  lockedPaths = [
    [ "metadata_dir" ]
    [ "data_dir" ]
    [ "replication_factor" ]
    [ "replication_mode" ]
    [ "rpc_bind_addr" ]
    [ "rpc_secret" ]
    [ "rpc_secret_file" ]
    [ "kubernetes_discovery" ]
    [
      "s3_api"
      "api_bind_addr"
    ]
    [
      "admin"
      "api_bind_addr"
    ]
    [
      "admin"
      "admin_token"
    ]
    [
      "admin"
      "admin_token_file"
    ]
    [
      "admin"
      "metrics_token"
    ]
    [
      "admin"
      "metrics_token_file"
    ]
    [
      "admin"
      "metrics_require_token"
    ]
  ];

  hardening = {
    allowPrivilegeEscalation = false;
    capabilities.drop = [ "ALL" ];
    readOnlyRootFilesystem = true;
  };

  # The fields `GarageNode::crd()` derives from the `Node` struct in
  # src/rpc/kubernetes.rs: a hostname, an IP address, and a port.
  garageNodeSpec = {
    group = "deuxfleurs.fr";
    names = {
      kind = "GarageNode";
      plural = "garagenodes";
      singular = "garagenode";
    };
    scope = "Namespaced";
    versions = [
      {
        name = "v1";
        served = true;
        storage = true;
        schema.openAPIV3Schema = {
          type = "object";
          required = [ "spec" ];
          properties.spec = {
            type = "object";
            required = [
              "address"
              "hostname"
              "port"
            ];
            properties = {
              address = {
                type = "string";
                format = "ip";
              };
              hostname.type = "string";
              port = {
                type = "integer";
                format = "uint16";
                minimum = 0;
              };
            };
          };
        };
      }
    ];
  };
in
{
  meta = {
    version = release;
    description = "Garage S3-compatible object store, replicated across three pods by default";
    owner = "platform";
    lifecycle = "stateful";
    defaultAliases = [ "garage" ];
    conflictsWith = [
      {
        key = "cluster:garage";
        reason = "Each `garage` instance creates the cluster-wide `garagenodes.deuxfleurs.fr` CustomResourceDefinition for pod discovery, so two instances cannot share a cluster.";
      }
    ];
  };

  assertions =
    { config, ... }:
    [
      {
        assertion = config.replicas != 2;
        option = "replicas";
        message = "`replicas` is set to 2, which this package does not allow. In a two-pod Garage cluster, every write requires both pods, so losing either pod stops writes instead of adding fault tolerance.";
        fix = "Set `replicas` to 1 (single pod, no replication) or to 3 or more (three-way replication, tolerates one pod down).";
      }
    ];

  options = {
    image = kix.options.image {
      repository = "docker.io/dxflrs/garage";
      tag = release;
      digest = "sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013";
      description = "Container image for the Garage server.";
    };

    replicas = lib.mkOption {
      type = lib.types.ints.positive;
      # Not from the availability level: the replication factor follows the
      # count, and Garage refuses to start when it changes under data.
      default = 3;
      description = "Number of Garage pods (defaults to `3` at every availability level). `1` runs a single pod without replication (`replication_factor = 1`); `3` or more store three copies of each object (`replication_factor = 3`); `2` is not allowed. Scale down by at most one pod per deploy. Do not switch an instance with existing data between `1` and `3` or more: Garage refuses to start if `replication_factor` changes on existing metadata, so copy buckets to a new instance instead.";
    };

    storage =
      let
        volume = what: size: {
          size = lib.mkOption {
            type = kix.types.quantity;
            default = size;
            description = "Requested size for each pod's ${what} PersistentVolumeClaim. Kubernetes does not resize existing StatefulSet PersistentVolumeClaims in place, so changing this value affects only newly created claims.";
          };
          storageClassName = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "StorageClass name for each pod's ${what} volume. When `null`, uses the class from the `storageClasses` dependency if bound, or the cluster's default StorageClass otherwise.";
          };
        };
      in
      {
        # Garage keeps two metadata snapshots beside the live database.
        metadata = volume "metadata" "5Gi";
        data = volume "data" "10Gi" // {
          size = lib.mkOption {
            type = kix.types.quantity;
            default = "10Gi";
            description = "Requested size for each pod's data PersistentVolumeClaim, and the storage capacity assigned to each pod in the Garage cluster layout. Kubernetes does not resize existing StatefulSet PersistentVolumeClaims in place, so changing this value updates the layout capacity for every pod while leaving existing volume claims at their old size.";
          };
        };
      };

    settings = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        block_size = "10M";
        compression_level = 2;
      };
      description = "Extra `garage.toml` settings merged over the package defaults. Set a key to `null` to remove a default (such as `metadata_auto_snapshot_interval = null`). Cannot override keys managed by this package: `metadata_dir`, `data_dir`, `replication_factor`, `replication_mode`, `rpc_bind_addr`, `rpc_secret`, `rpc_secret_file`, `kubernetes_discovery`, `s3_api.api_bind_addr`, `admin.api_bind_addr`, `admin.admin_token`, `admin.admin_token_file`, `admin.metrics_token`, `admin.metrics_token_file`, and `admin.metrics_require_token` (or remove `s3_api.s3_region`).";
    };

    env = kix.options.env // {
      description = "Extra environment variables for the `garage` container. Cannot set variables managed or reserved by this package: `GARAGE_CONFIG_FILE`, `GARAGE_RPC_SECRET`, `GARAGE_RPC_SECRET_FILE`, `GARAGE_ADMIN_TOKEN`, `GARAGE_ADMIN_TOKEN_FILE`, `GARAGE_METRICS_TOKEN`, and `GARAGE_METRICS_TOKEN_FILE`.";
    };

    # Garage buffers up to block_ram_buffer_max (256MiB by default,
    # src/util/config.rs) of blocks for slow peers, on top of its tables.
    resources = kix.options.resources {
      requests = {
        cpu = "100m";
        memory = "512Mi";
      };
      limits = {
        cpu = "1";
        memory = "1Gi";
      };
    };

    layoutJob.image = kix.options.image {
      inherit (kix.healthCheck.runtimes.python.image) repository tag digest;
      description = "Python container image for the Job that assigns the Garage cluster layout.";
    };

    metrics = kix.options.monitor;
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        rpcSecret,
        adminToken,
        storageClasses ? null,
        ...
      }:
      let
        replicationFactor = if config.replicas == 1 then 1 else 3;

        rpc = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "rpcSecret";
          dep = rpcSecret;
          keys = [ "secret" ];
        };
        admin = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "adminToken";
          dep = adminToken;
          keys = [ "token" ];
        };

        classOf =
          volume:
          if volume.storageClassName != null then
            volume.storageClassName
          else if storageClasses != null then
            storageClasses.out.storageClassName
          else
            null;

        builtinSettings = {
          metadata_dir = metadataDir;
          data_dir = dataDir;
          metadata_auto_snapshot_interval = "6h";
          replication_factor = replicationFactor;
          rpc_bind_addr = "[::]:${toString ports.rpc}";
          kubernetes_discovery = {
            namespace = scope.namespaceName;
            service_name = name;
            skip_crd = true;
          };
          s3_api = {
            api_bind_addr = "[::]:${toString ports.s3}";
            s3_region = "garage";
          };
          admin.api_bind_addr = "[::]:${toString ports.admin}";
        };

        settings = lib.filterAttrsRecursive (_: v: v != null) (
          kix.mergeGuarded {
            inherit scope;
            option = "settings";
            locked = lockedPaths;
          } builtinSettings config.settings
        );

        region =
          settings.s3_api.s3_region or (scope.fail {
            option = "settings.s3_api.s3_region";
            message = "`settings.s3_api.s3_region` is `null`, which removes the S3 region from `garage.toml`. Garage requires `s3_region` to start and applications need it to sign S3 requests, so Kix cannot build the Garage configuration.";
            fix = "Set `settings.s3_api.s3_region` to a region name (such as `\"eu-west-1\"`), or remove `s3_api.s3_region` from `settings` to use the default (`\"garage\"`).";
          });

        garageEnv = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            owned = [
              {
                vars.GARAGE_CONFIG_FILE = "${configDir}/garage.toml";
                from = "the `garage.toml` ConfigMap built from `settings` (set `garage.toml` keys in `settings` instead)";
              }
              {
                vars.GARAGE_RPC_SECRET = rpc.out.keyRef "secret";
                names = [ "GARAGE_RPC_SECRET_FILE" ];
                from = "the `rpcSecret` dependency";
              }
              {
                vars.GARAGE_ADMIN_TOKEN = admin.out.keyRef "token";
                names = [ "GARAGE_ADMIN_TOKEN_FILE" ];
                from = "the `adminToken` dependency";
              }
              {
                names = [
                  "GARAGE_METRICS_TOKEN"
                  "GARAGE_METRICS_TOKEN_FILE"
                ];
                reason = "this package serves `/metrics` without a bearer token so its ServiceMonitor can scrape metrics, and restricts access to the admin Service with network policy.";
              }
            ];
          } config.env
        );

        afterLayout = scope.augmentEdge [ self.layoutJob ];

        layoutLabels = {
          "app.kubernetes.io/name" = "garage-layout";
          "app.kubernetes.io/instance" = name;
        };

        tcpProbe = {
          tcpSocket.port = "s3";
          periodSeconds = 10;
          timeoutSeconds = 3;
          failureThreshold = 3;
        };

        claim = volumeName: volume: {
          metadata.name = volumeName;
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            resources.requests.storage = toString volume.size;
          }
          // lib.optionalAttrs (classOf volume != null) { storageClassName = classOf volume; };
        };
      in
      {
        crds.GarageNode = scope.mkCRD {
          spec = garageNodeSpec;
          # Each pod writes its own object again every discovery round.
          holdsData = false;
          controller = self.statefulSet;
        };

        configMap = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-config";
          # Garage refuses to start without a region, so the build does too.
          data."garage.toml" = builtins.seq region (toml settings);
        };

        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
        };

        rbac =
          let
            inherit (scope.rbac) allow grant group;
          in
          scope.rbac.mkRoleSet scope {
            subjects = [
              {
                kind = "ServiceAccount";
                name = self.serviceAccount.out.name;
                namespace = scope.namespaceName;
              }
            ];
            roles."${name}-discovery" = grant [
              (
                (group "deuxfleurs.fr" [ "garagenodes" ]).garagenodes
                |> allow [
                  "get"
                  "list"
                  "create"
                  "update"
                ]
              )
            ];
          };

        # The layout Job reads which Kubernetes node each pod runs on.
        layoutServiceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          name = "${name}-layout";
        };

        layoutRbac =
          let
            inherit (scope.rbac) allow core grant;
          in
          scope.rbac.mkRoleSet scope {
            subjects = [
              {
                kind = "ServiceAccount";
                name = self.layoutServiceAccount.out.name;
                namespace = scope.namespaceName;
              }
            ];
            roles."${name}-layout" = grant [
              (
                core.pods
                |> allow [
                  "get"
                  "list"
                ]
              )
            ];
          };

        # The zone label of the node each pod runs on. Named for the
        # namespace too, since a ClusterRole is cluster-wide.
        layoutClusterRbac =
          let
            inherit (scope.rbac) allow core grant;
          in
          scope.rbac.mkClusterRoleSet scope {
            subjects = [
              {
                kind = "ServiceAccount";
                name = self.layoutServiceAccount.out.name;
                namespace = scope.namespaceName;
              }
            ];
            roles."${name}-${scope.namespaceName}-layout-nodes" = grant [
              (core.nodes |> allow [ "get" ])
            ];
          };

        statefulSet =
          {
            inherit name;
            requires = builtins.attrValues self.crds;
            spec = {
              headlessService = self.headlessService;
              inherit (config) replicas;
              # Each pod finds the others through their GarageNode objects,
              # so none waits for another to start.
              podManagementPolicy = "Parallel";
              selector.matchLabels = scope.selectorLabels;
              template = {
                metadata.annotations = {
                  "checksum/config" = self.configMap.out.contentHash;
                }
                # A secret-ref has no contentHash, so a new value there does
                # not restart the pods.
                // lib.optionalAttrs (rpc.out ? contentHash) { "checksum/rpcSecret" = rpc.out.contentHash; }
                // lib.optionalAttrs (admin.out ? contentHash) { "checksum/adminToken" = admin.out.contentHash; };
                spec = {
                  serviceAccount = self.serviceAccount;
                  enableServiceLinks = false;
                  # Garage stops its listeners and workers on SIGTERM and
                  # needs no longer than the Kubernetes default.
                  terminationGracePeriodSeconds = 30;
                  # The image is a static binary on an empty filesystem
                  # with no user. Garage writes only its two directories.
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 1000;
                    runAsGroup = 1000;
                    fsGroup = 1000;
                    fsGroupChangePolicy = "OnRootMismatch";
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    {
                      name = "garage";
                      image = kix.image.ref config.image;
                      imagePullPolicy = config.image.pullPolicy;
                      command = [
                        "/garage"
                        "server"
                      ];
                      env = garageEnv;
                      ports = [
                        (kix.port "s3" ports.s3)
                        (kix.port "rpc" ports.rpc)
                        (kix.port "admin" ports.admin)
                      ];
                      readinessProbe = tcpProbe;
                      livenessProbe = tcpProbe;
                      # Opening a large LMDB database after an unclean stop
                      # can take minutes.
                      startupProbe = tcpProbe // {
                        failureThreshold = 60;
                      };
                      inherit (config) resources;
                      securityContext = hardening;
                      # The claim templates' volumes; the StatefulSet
                      # declares them.
                      volumeMounts = [
                        {
                          name = "metadata";
                          mountPath = metadataDir;
                        }
                        {
                          name = "data";
                          mountPath = dataDir;
                        }
                      ];
                    }
                  ];
                };
              };
              volumeClaimTemplates = [
                (claim "metadata" config.storage.metadata)
                (claim "data" config.storage.data)
              ];
            };
          }
          |> kix.withMountsOn "garage" [
            (kix.mount.configMap self.configMap {
              name = "config";
              mountPath = configDir;
              readOnly = true;
            })
          ]
          |> scope.mkStatefulSet;

        # Governs the pods' DNS names. The pods find each other by the
        # addresses in their GarageNode objects, not through it. It selects
        # through `rawSelector` because the StatefulSet names it.
        headlessService = scope.mkResource {
          apiVersion = "v1";
          kind = "Service";
          name = "${name}-headless";
          labels."app.kubernetes.io/component" = "headless";
          spec = {
            clusterIP = "None";
            publishNotReadyAddresses = true;
            selector = self.statefulSet.rawSelector;
            # Pod DNS names do not depend on the ports. The admin port is
            # here for the layout Job, which talks to pod 0 by its own
            # name, and is the only port that reading this Service opens.
            ports = [
              {
                name = "admin";
                port = ports.admin;
                targetPort = ports.admin;
                protocol = "TCP";
              }
            ];
          };
        };

        service =
          self.statefulSet
          |> kix.service.fromWorkload {
            inherit name;
            labels."app.kubernetes.io/component" = "s3";
            ports = [
              {
                name = "s3";
                port = ports.s3;
                targetPort = "s3";
                protocol = "TCP";
              }
            ];
          }
          |> scope.mkResource;

        adminService =
          self.statefulSet
          |> kix.service.fromWorkload {
            name = "${name}-admin";
            labels."app.kubernetes.io/component" = "admin";
            ports = [
              {
                name = "admin";
                port = ports.admin;
                targetPort = "admin";
                protocol = "TCP";
              }
            ];
          }
          |> scope.mkResource;

        layoutScript = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-layout";
          data."layout.py" = builtins.readFile ./layout.py;
        };

        layoutJob =
          {
            name = "${name}-layout";
            # Apart from the server's selector labels, so the Services do
            # not select the Job's pod.
            labels = layoutLabels;
            spec = {
              backoffLimit = 3;
              activeDeadlineSeconds = 900;
              template.metadata.labels = layoutLabels;
              template.spec = {
                restartPolicy = "Never";
                serviceAccount = self.layoutServiceAccount;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = 65534;
                  runAsGroup = 65534;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  {
                    name = "layout";
                    image = kix.image.ref config.layoutJob.image;
                    imagePullPolicy = config.layoutJob.image.pullPolicy;
                    command = [
                      "python3"
                      "/layout/layout.py"
                    ];
                    env = kix.mkEnvVars {
                      PYTHONDONTWRITEBYTECODE = "1";
                      # Pod 0: staged layout changes live on the pod that
                      # received them until gossip spreads them.
                      GARAGE_ADMIN_URL = "http://${self.statefulSet.out.name}-0.${self.headlessService.out.fqdn}:${toString ports.admin}";
                      ZONE_LABEL = clusterConfig.cluster.topology.zoneKey;
                      POD_NAMESPACE = scope.namespaceName;
                      POD_SELECTOR = lib.concatStringsSep "," (
                        lib.mapAttrsToList (k: v: "${k}=${v}") self.statefulSet.out.selector
                      );
                      GARAGE_ADMIN_TOKEN = admin.out.keyRef "token";
                      NODE_PREFIX = "${self.statefulSet.out.name}-";
                      REPLICAS = toString config.replicas;
                      REPLICATION_FACTOR = toString replicationFactor;
                      CAPACITY = toString (kix.parseQuantity "storage" config.storage.data.size);
                      WAIT_SECONDS = "600";
                    };
                    resources = {
                      requests = {
                        cpu = "50m";
                        memory = "64Mi";
                      };
                      limits.memory = "128Mi";
                    };
                    securityContext = hardening;
                  }
                ];
              };
            };
          }
          |> kix.withMountsOn "layout" [
            (kix.mount.configMap self.layoutScript {
              mountPath = "/layout";
              readOnly = true;
            })
          ]
          |> scope.mkJob;

        root = {
          resource = self.service;
          # Garage serves nothing until the layout is applied. The pods'
          # DNS names need the headless Service.
          requires = [
            self.layoutJob
            self.headlessService
          ];
          # Every address carries the layout Job: before the layout exists
          # Garage answers S3 and admin calls with "Layout not ready".
          out = {
            url = afterLayout (self.service.out.url { port = ports.s3; });
            host = afterLayout self.service.out.fqdn;
            port = toString ports.s3;
            inherit region replicationFactor;
            adminUrl = afterLayout (self.adminService.out.url { port = ports.admin; });
            adminToken = admin;
            version = kix.image.version config.image;
          };
        };
      }
    )

    (
      {
        self,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      let
        sel = ''namespace="${scope.namespaceName}",service="${self.adminService.out.name}"'';
        by = "namespace, service";
        instance = "${scope.namespaceName}/${name}";
      in
      kix.monitor {
        service = "adminService";
        port = "admin";
        alerts = {
          GarageMetricsAbsent = {
            expr = "absent(cluster_healthy{${sel}})";
            "for" = "5m";
            severity = "critical";
            summary = "No Garage pods are reporting cluster metrics.";
            description = "No pod in Garage instance ${instance} has reported cluster metrics on its admin port for 5 minutes, so all pods may be down. Run `kubectl get pods -n ${scope.namespaceName}` and check the `garage` container logs.";
          };
          GarageUnavailable = {
            expr = "min by (${by}) (cluster_available{${sel}}) == 0";
            "for" = "5m";
            severity = "critical";
            summary = "Garage lost quorum on one or more data partitions.";
            description = "Garage instance ${instance} lacks a quorum of connected storage nodes for one or more partitions, so S3 reads and writes to those partitions are failing. Run `garage status` in a running Garage pod to see which pods are down.";
          };
          GarageNodeDisconnected = {
            expr = "min by (${by}) (cluster_healthy{${sel}}) == 0";
            "for" = "15m";
            severity = "warning";
            summary = "A Garage storage node is disconnected.";
            description = "Garage instance ${instance} has had a layout storage node disconnected for 15 minutes. Losing another node will stop S3 reads and writes. Check pod status and run `garage status` in a running Garage pod; if a pod returned with an empty metadata volume and a new node ID, delete the layout Job and run `kix deploy` again.";
          };
          GarageResyncErrors = {
            expr = "max by (${by}) (block_resync_errored_blocks{${sel}}) > 0";
            "for" = "1h";
            severity = "critical";
            summary = "Garage cannot copy data blocks between pods.";
            description = "At least one pod in Garage instance ${instance} has failed to copy {{ $value }} data blocks from peer pods for 1 hour, which indicates that data is likely lost. Run `garage block list-errors` in each Garage pod to inspect the failing blocks.";
          };
        };
      } args
    )
  ];
}
