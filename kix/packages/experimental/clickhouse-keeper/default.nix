# ClickHouse Keeper, a quorum run by the Altinity operator.
#
# One ClickHouseKeeperInstallation CR, built through the operator package's
# builder. The operator turns it into one StatefulSet per replica, the
# Services between them, and a PodDisruptionBudget that lets one replica go
# at a time. Three replicas is the default and the smallest quorum that
# survives losing one; the scorecard cannot see operator-created pods, so
# high availability has to be the default here and not something a rule
# reminds you of.
#
# Kix derives spread only for workloads it renders, so the pod template
# carries `kix.availability.spreadConstraints` for the instance's
# availability level. At `node` each node holds at most one replica, and a
# replica with no free node waits Pending, because two replicas on one node
# would take the quorum with that node. At `zone` the same holds per zone,
# so three replicas need three zones.
#
# The Service the operator creates (`keeper-<name>`) is described with a
# ServiceRef, not rendered a second time, so `out.host` carries dependency
# context and the endpoint fact: a ClickHouseInstallation that puts it in
# its spec waits for the quorum and gets the network policy edge.
#
# Traffic between the replicas (raft) runs between pods that no build
# knows about, so no address can carry that edge. The package states it as
# a policy over the operator's pod labels.
#
# Each replica serves Prometheus metrics on TCP 7000 (`/metrics`), set
# through the CHK's `prometheus/*` settings.
#
# Dependencies:
#   clickhouseOperator (required)  the CRD and out.mkKeeperInstallation
#   storageClasses (optional)      storageClassName when the option is
#                                  unset; absent means the cluster default
#   prometheus (optional)          a PodMonitor on every replica's metrics
#                                  endpoint, and the alerts below, while
#                                  `metrics.enabled`
#
# Alerts: a PrometheusRule `<instance>-alerts` selects the PodMonitor's
# series (`job` is `<namespace>/<instance>`).
#   ClickHouseKeeperDown (critical)                no replica answers a
#                                                  scrape. Replicated tables
#                                                  on the servers go
#                                                  read-only.
#   ClickHouseKeeperQuorumLost (critical)          replicas answer but none
#                                                  is the leader, or the
#                                                  leader has too few
#                                                  in-sync followers for a
#                                                  majority, so the quorum
#                                                  takes no writes.
#   ClickHouseKeeperFollowersNotSynced (warning)   the leader has fewer
#                                                  in-sync followers than
#                                                  `replicas - 1`; renders
#                                                  only with `replicas`
#                                                  above 1.
#   ClickHouseKeeperMemorySoftLimit (warning)      a replica is over its
#                                                  memory soft limit and
#                                                  refuses requests that
#                                                  would grow it.
# One replica down while the quorum holds is left to TargetDown and
# KubeStatefulSetReplicasMismatch in prometheus-default-rules, a full volume
# to KubePersistentVolumeFillingUp, and the servers' view of Keeper to
# clickhouse-cluster's ClickHouseKeeperSessionLost.
#
# Upgrades: a version of this package that adds the metrics endpoint
# changes the CHK's settings, so the operator restarts each replica once.
# A new image restarts each replica once too, one at a time, and the
# quorum holds while each one restarts. Keeper reads the raft log and
# snapshots the previous LTS line wrote. Keeper 26.3 cannot read
# snapshot format 8, the default of 26.8, so this package keeps 26.8 on
# format 6 (see write_snapshot_version below). Going back to 26.3 needs
# `kix deploy --accept-migrations`, because a deploy with an older
# major.minor version stops with `[K3398]`, and can need a manual step.
# The operator writes the older settings into the replicas' shared config
# before it restarts them, and a 26.8 replica still running
# reloads them and writes its next snapshot in format 8. Keeper 26.3 then
# refuses to start on that replica with "Unsupported snapshot version 8".
# Move that replica's newest snapshot out of
# /var/lib/clickhouse-keeper/coordination/snapshots and delete the pod.
# Keeper then loads the older format 6 snapshot and replays its log. Move
# Keeper and clickhouse-cluster to a new LTS line together.
#
# `out`:
#   out.host    "keeper-<name>.<ns>.svc..." (the operator's Service)
#   out.port    "2181"
#   out.version the Keeper version `image.tag` names
#
# root = the ServiceRef.

{
  scope,
  lib,
  kix,
  availability,
}:
let
  # ClickHouse versions have four parts, and the image tag is the version.
  release = "26.8.81.5";

  name = scope.instanceName;
  clientPort = 2181;
  metricsPort = 7000;
  # The PodMonitor's name, which the alert selector's `job` label carries.
  podMonitorName = name;
in
{
  meta = {
    version = release;
    description = "ClickHouse Keeper quorum via a ClickHouseKeeperInstallation CR";
    lifecycle = "stateful";
    defaultAliases = [ "clickhouseKeeper" ];
    k8s.minVersion = "1.25";
  };

  deps.clickhouseOperator.instanceOf = {
    package = "experimental.clickhouse-operator";
    reads = [ "mkKeeperInstallation" ];
  };

  options = {
    image = kix.options.image {
      repository = "docker.io/clickhouse/clickhouse-keeper";
      tag = release;
      digest = "sha256:3c695ddadfdcb4cf586baf5cb7b8513178667e788d20eb432d3789079f11e505";
    };

    replicas = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3;
      description = ''
        Keeper replicas: 1, or an odd number. Three is the smallest quorum
        that survives the loss of one. An even count is refused, since it
        survives no more losses than one fewer replica.
      '';
    };

    storage = {
      size = lib.mkOption {
        type = lib.types.str;
        default = "5Gi";
        description = "Volume per replica for the raft log and snapshots.";
      };
      storageClassName = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "StorageClass for the volumes. Null takes it from the storageClasses dep, or the cluster default.";
      };
    };

    resources = kix.options.resources {
      requests = {
        cpu = "100m";
        memory = "256Mi";
      };
      limits = {
        cpu = "1";
        memory = "512Mi";
      };
    };

    extraSpec = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Extra fields merged into the generated `ClickHouseKeeperInstallation` spec. Cannot override the metrics endpoint's `prometheus/port` and `prometheus/endpoint` settings, `templates.podTemplates`, or fields that select another template (`defaults.templates.podTemplate`, `defaults.templates.hostTemplate`, `templates.hostTemplates`, and `useTemplates`), because the package's pod template enforces availability spread constraints.";
    };

    metrics = kix.options.monitor;
  };

  build = [
    (
      {
        self,
        config,
        scope,
        kix,
        clusterConfig,
        clickhouseOperator,
        storageClasses ? null,
        prometheus ? null,
        ...
      }:
      let
        # What the operator stamps on every pod of this installation.
        podSelector = clickhouseOperator.out.operandSelector.clickHouseKeeperInstallations name;

        storageClassName = kix.storage.classNameFor config.storage.storageClassName storageClasses;

        # The operator writes a budget with `maxUnavailable`, which lets
        # nothing go where pods have no owner.
        ownBudget = (clusterConfig.cluster.capabilities.podOwners or null) == false;

        baseSpec = {
          configuration.clusters = [
            (
              {
                name = "keeper";
                layout.replicasCount = config.replicas;
              }
              // (
                if ownBudget then
                  { pdbManaged = "no"; }
                else
                  # The operator's default, stated so the quorum's budget does
                  # not depend on it.
                  { pdbMaxUnavailable = 1; }
              )
            )
          ];
          # The operator's default Keeper config has no metrics endpoint.
          configuration.settings = {
            "prometheus/endpoint" = "/metrics";
            "prometheus/port" = toString metricsPort;
            "prometheus/metrics" = "true";
            "prometheus/events" = "true";
            "prometheus/asynchronous_metrics" = "true";
            # Keeper 26.8 writes snapshot format 8 by default, and Keeper
            # 26.3 refuses to start on it. Format 6 lets a 26.3 follower
            # take a snapshot from a 26.8 leader during the rolling upgrade,
            # and keeps the way back to 26.3. Remove this at the next LTS
            # bump, when no supported version predates format 8.
            "keeper_server/coordination_settings/write_snapshot_version" = "6";
            # Keeper keeps its latest log entries in memory, up to 1 GiB by
            # default and whatever the container's limit is. With the default
            # limit of 512Mi it then refuses writes, also after a restart.
            # Older entries are read from the volume.
            "keeper_server/coordination_settings/latest_logs_cache_size_threshold" = toString (
              128 * 1024 * 1024
            );
          };
          defaults.templates = {
            podTemplate = "keeper";
            dataVolumeClaimTemplate = "data";
          };
          templates = {
            podTemplates = [
              {
                name = "keeper";
                spec = {
                  # The image's own user. The entrypoint skips its change of
                  # owner then, so `fsGroup` makes the volume writable.
                  automountServiceAccountToken = false;
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 101;
                    runAsGroup = 101;
                    fsGroup = 101;
                    # Only the first start changes the owner of every file.
                    fsGroupChangePolicy = "OnRootMismatch";
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    {
                      name = "clickhouse-keeper";
                      image = kix.image.ref config.image;
                      imagePullPolicy = config.image.pullPolicy;
                      inherit (config) resources;
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        capabilities.drop = [ "ALL" ];
                      };
                      # A scrape finds only a port the container declares.
                      # The operator adds Keeper's own ports to this list.
                      ports = [
                        {
                          name = "metrics";
                          containerPort = metricsPort;
                        }
                      ];
                    }
                  ];
                }
                // lib.optionalAttrs (config.replicas > 1) {
                  topologySpreadConstraints = kix.availability.spreadConstraints {
                    level = availability;
                    selector = podSelector;
                    topology = clusterConfig.cluster.topology;
                  };
                };
              }
            ];
            volumeClaimTemplates = [
              {
                name = "data";
                spec = {
                  accessModes = [ "ReadWriteOnce" ];
                  resources.requests.storage = config.storage.size;
                }
                // lib.optionalAttrs (storageClassName != null) { inherit storageClassName; };
              }
            ];
          };
        };

        # The pod template is locked against extraSpec, so its spread is
        # final here.
        placementProblems = kix.availability.operandProblems {
          level = availability;
          what = "The ClickHouseKeeperInstallation `${name}`";
          option = "replicas";
          inherit (config) replicas;
          podSpec = (builtins.head baseSpec.templates.podTemplates).spec;
          podLabels = podSelector;
          namespace = scope.namespaceName;
          topology = clusterConfig.cluster.topology;
          zones = clusterConfig.cluster.capabilities.availabilityZones or null;
        };

        netpol = if scope.networkPolicyEnforcer == null then null else scope.networkPolicyEnforcer.netpol;
        mkOperandPolicy =
          suffix:
          {
            ingress ? [ ],
            egress ? [ ],
          }:
          kix.operandPolicy {
            inherit scope ingress egress;
            name = "${name}-keeper-${suffix}";
            operandOf = self.keeper;
            selector = podSelector;
          };
      in
      # Raft needs a majority. Two replicas stop when either one is lost, and
      # every ReplicatedMergeTree table on the servers goes read-only with them.
      if lib.mod config.replicas 2 == 0 then
        scope.fail {
          option = "replicas";
          message = "replicas is ${toString config.replicas}. A Keeper quorum needs a majority, so an even count survives no more losses than one fewer replica.";
          fix = "Set config.replicas to 1 or an odd number (3 survives the loss of one).";
        }
      else if placementProblems != [ ] then
        scope.fail placementProblems
      else
        {
          disruptionBudget =
            if ownBudget then
              scope.mkResource {
                apiVersion = "policy/v1";
                kind = "PodDisruptionBudget";
                inherit name;
                annotations.${kix.keys.operandOf} =
                  "clickhouse-keeper.altinity.com/ClickHouseKeeperInstallation/${self.keeper.out.name}";
                spec =
                  kix.availability.budget {
                    inherit (clusterConfig.cluster) capabilities;
                    inherit (config) replicas;
                    maxUnavailable = 1;
                  }
                  // {
                    selector.matchLabels = podSelector;
                  };
              }
            else
              null;

          keeper = clickhouseOperator.out.mkKeeperInstallation scope {
            inherit name;
            # Keeper refuses a snapshot in a newer format than its own
            # (KeeperSnapshotManager.cpp upstream).
            dataVersion = kix.image.minorVersion config.image;
            spec = kix.mergeGuarded {
              inherit scope;
              # The replica count is the quorum, the pod template carries
              # the image and the spread, the volume has its option.
              locked = [
                "configuration.clusters"
                "templates.podTemplates"
                # A pod template named elsewhere, a host template, or a
                # ClickHouseInstallationTemplate could give the pods a
                # template without the spread.
                "defaults.templates.podTemplate"
                "defaults.templates.hostTemplate"
                "templates.hostTemplates"
                "useTemplates"
                "templates.volumeClaimTemplates"
                [
                  "configuration"
                  "settings"
                  "prometheus/port"
                ]
                [
                  "configuration"
                  "settings"
                  "prometheus/endpoint"
                ]
              ];
            } baseSpec config.extraSpec;
          };

          service = scope.mkServiceRef {
            name = "keeper-${name}";
            selector = podSelector;
            ports = [
              {
                name = "zk";
                port = clientPort;
                protocol = "TCP";
              }
            ];
            requires = [ self.keeper ];
          };

          podMonitor =
            if config.metrics.enabled && prometheus != null then
              prometheus.out.mkPodMonitor scope {
                name = podMonitorName;
                spec = {
                  selector.matchLabels = podSelector;
                  podMetricsEndpoints = [
                    (
                      {
                        # Kix does not see the operator's pods, so the scrape
                        # egress rule needs the number.
                        portNumber = metricsPort;
                        path = "/metrics";
                      }
                      // lib.optionalAttrs (config.metrics.interval != null) { inherit (config.metrics) interval; }
                    )
                  ];
                };
              }
            else
              null;

          # Raft between the replicas, and name resolution for it.
          peerEgress = mkOperandPolicy "egress" {
            egress = [
              netpol.dnsEgressRule
            ]
            ++ (netpol.mkSelfRules { selector = podSelector; }).egress;
          };
          peerIngress = mkOperandPolicy "ingress" {
            ingress = (netpol.mkSelfRules { selector = podSelector; }).ingress;
          };

          root = {
            resource = self.service;
            requires = [
              self.keeper
              self.peerEgress
              self.peerIngress
            ];
            out = {
              host = self.service.out.fqdn;
              port = toString clientPort;
              version = kix.image.version config.image;
              extraImages = [ (kix.image.ref config.image) ];
            };
          };
        }
    )

    # kix.alerts reads `scope` and `prometheus` from the arguments it is
    # called with, so the wrapper names them for the build to pass.
    (
      {
        config,
        scope,
        prometheus ? null,
        ...
      }@args:
      let
        ns = scope.namespaceName;
        sel = ''namespace="${ns}",job="${ns}/${podMonitorName}"'';
        keeper = "ClickHouse Keeper ${ns}/${name}";
        replicaCount = toString config.replicas;
      in
      kix.alerts {
        alerts = {
          ClickHouseKeeperDown = {
            expr = kix.targetDownExpr {
              by = [
                "namespace"
                "job"
              ];
              selector = sel;
            };
            "for" = "10m";
            severity = "critical";
            summary = "No ClickHouse Keeper replica answers.";
            description = "No replica of ${keeper} has answered a scrape for 10 minutes. ClickHouse servers that use it lose their Keeper session, and their replicated tables go read-only. Check kubectl get chk ${name} -n ${ns} and its pods.";
          };
          # A replica reports every Keeper metric as 0 until its server is
          # active, so the 5m `for` rides out a restart. A one-replica
          # quorum is its own leader and has no followers to lose.
          ClickHouseKeeperQuorumLost = {
            expr =
              "max by (namespace, job) (ClickHouseAsyncMetrics_KeeperIsLeader{${sel}}) == 0"
              +
                lib.optionalString (config.replicas > 1)
                  " or (max by (namespace, job) (ClickHouseAsyncMetrics_KeeperSyncedFollowers{${sel}}) < ${toString (config.replicas / 2)} and on (namespace, job) max by (namespace, job) (ClickHouseAsyncMetrics_KeeperIsLeader{${sel}}) == 1)";
            "for" = "5m";
            severity = "critical";
            summary = "ClickHouse Keeper has lost its quorum.";
            description = "For 5 minutes ${keeper} has had no leader, or a leader with too few in-sync followers for a majority of its ${replicaCount} replicas, so it accepts no writes and replicated tables on the servers go read-only. Check that a majority of its replicas run and reach each other on the raft port, and read their logs.";
          };
          ClickHouseKeeperMemorySoftLimit = {
            expr = "max by (namespace, job, pod) (ClickHouseAsyncMetrics_KeeperIsExceedingMemorySoftLimitHit{${sel}}) == 1";
            "for" = "10m";
            severity = "warning";
            summary = "ClickHouse Keeper is over its memory soft limit.";
            description = "{{ $labels.pod }} of ${keeper} has been over its memory soft limit for 10 minutes, and refuses requests that would grow its memory, such as creating nodes. By default the limit is 90% of the container's memory. Raise resources.limits.memory, or find what fills Keeper with nodes or watches.";
          };
        }
        // lib.optionalAttrs (config.replicas > 1) {
          # Only the leader reports followers; the other replicas report 0.
          ClickHouseKeeperFollowersNotSynced = {
            expr = "max by (namespace, job) (ClickHouseAsyncMetrics_KeeperSyncedFollowers{${sel}}) < ${toString (config.replicas - 1)} and on (namespace, job) max by (namespace, job) (ClickHouseAsyncMetrics_KeeperIsLeader{${sel}}) == 1";
            "for" = "15m";
            severity = "warning";
            summary = "ClickHouse Keeper has followers out of sync.";
            description = "The leader of ${keeper} has had {{ $value }} in-sync followers of ${toString (config.replicas - 1)} for 15 minutes, so the quorum survives fewer replica losses than its ${replicaCount} replicas allow. Check the replicas that are behind or not running.";
          };
        };
      } args
    )
  ];
}
