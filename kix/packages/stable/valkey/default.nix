# valkey: Valkey, a Redis-compatible data store, as one StatefulSet on the
# official image. Below availability level "node" it runs one standalone
# pod; from "node" up, three pods, each with a Sentinel sidecar, fail over
# automatically. Pod 0 is the primary on a first start. Each Sentinel then
# saves the current primary on its pod's data volume, so a restarted pod does
# not go back to an earlier one. When all pods stopped, valkey-server starts
# again once more than half of the pods have told what they saved. Sentinel
# promotes a pod only when it has been in sync with the primary since it
# started. Otherwise a pod that was away could bring back old data. A primary
# that stopped without a handover, and that another pod can replace, waits
# until Sentinel has done so. Otherwise both would take writes.
#
# Required dependency `valkeyPassword`: a secret in this namespace, aliased
# `valkeyPassword`, with key `password`. Auth is always on. A secret that also
# declares `second-password` lets clients in with either one, so that the
# password can change one client at a time.
#
# `out` honours `kix.contracts.redis`: `host`, `port`, `credentials` (the
# valkeyPassword secret), `tls = false`, and `sentinel`: null, or with
# Sentinel `{ port; primarySet; }`. It also keeps the Service's `name` and `fqdn`.
# A consumer in another namespace names this instance with a `ref`, and reads
# the password from a secret of its own, because a pod cannot read
# `credentials` from there. With Sentinel the Service also reaches replicas, so
# a client that writes asks Sentinel for the primary, without AUTH. It also
# carries `version`, the Valkey version `image.tag` names.
#
# Upgrades: Valkey 9.2 reads the data files of 9.1, 9.0, and 8.1, so a
# deploy from any of them restarts the pods and keeps the data. With
# Sentinel the pods restart one at a time, from the highest ordinal down.
# The preStop hook hands the primary role to a replica, and a pod is Ready
# only when it is in sync, so the next restart always has a replica with all
# the data. Valkey 9.0 and later hand over without losing a confirmed write
# (`SENTINEL FAILOVER ... COORDINATED`). A Valkey 9.2
# primary sends each replica the data format of the replica's own version,
# so pods of the two versions replicate during the restart. Valkey 9.2
# writes its RDB and AOF files in format version 81, which Valkey 9.1
# refuses to load, and a replica writes such a file as soon as it syncs
# from a 9.2 primary. A deploy with an older major.minor version therefore
# stops with `[K3398]`. To go back to 9.1, run BGREWRITEAOF on every pod,
# then deploy the older image with `settings.rdb-version-check = "relaxed"`
# and `--accept-migrations`. Valkey 9.1 then loads the files, unless they
# hold a path hash (a key written with the PH* commands that 9.2 adds),
# which 9.1 cannot read. The rewrite matters because a pod whose AOF logged
# a command 9.1 does not know since its last rewrite fails to start on 9.1,
# even when the key is gone. Valkey 8.1 cannot read the files of 9.0 or
# later, unless the same steps are taken and no hash has fields with their
# own expiry (set with HSETEX or HEXPIRE).

{
  scope,
  lib,
  kix,
  availability,
}:

let
  release = "9.2.2";

  name = scope.instanceName;

  ports = {
    valkey = 6379;
    sentinel = 26379;
    metrics = 9121;
  };
  # The name Sentinel monitors the primary under, published as
  # `out.sentinel.primarySet`.
  primarySet = "primary";

  conf = import ./conf.nix { inherit lib kix; };

  hardening = {
    allowPrivilegeEscalation = false;
    capabilities.drop = [ "ALL" ];
    readOnlyRootFilesystem = true;
  };

  execProbe = mode: {
    exec.command = [
      "/opt/valkey/probe.sh"
      mode
    ];
  };
in
{
  meta = {
    version = release;
    description = "Valkey, a Redis-compatible data store: one primary, or a primary with replicas and Sentinel failover";
    owner = "platform";
    lifecycle = "stateful";
    defaultAliases = [ "redis" ];
    k8s.minVersion = "1.25";
  };

  assertions =
    { config, ... }:
    [
      # Without Sentinel every pod would start as a primary with its own
      # dataset behind one Service.
      {
        assertion = config.sentinel.enabled || config.replicas == 1;
        message = "replicas is ${toString config.replicas} with sentinel.enabled = false; standalone Valkey runs one pod. Set replicas = 1, or sentinel.enabled = true for a primary with replicas and failover.";
      }
      # Losing the primary's pod also loses its Sentinel, so the others
      # must still reach the quorum.
      {
        assertion = !config.sentinel.enabled || config.replicas >= 3;
        message = "replicas is ${toString config.replicas} with Sentinel on; a failover needs a quorum of Sentinels after the primary's pod is lost, which takes at least 3 pods. Set replicas = 3 or more, or sentinel.enabled = false for one standalone pod.";
      }
      {
        assertion = !config.sentinel.enabled || config.sentinel.quorum <= config.replicas - 1;
        message = "sentinel.quorum is ${toString config.sentinel.quorum} with replicas = ${toString config.replicas}; when the primary's pod is lost its Sentinel goes with it, leaving ${toString (config.replicas - 1)} to agree on the failover. Set sentinel.quorum to at most ${toString (config.replicas - 1)}, or raise replicas.";
      }
    ];

  options = {
    image = kix.options.image {
      repository = "docker.io/valkey/valkey";
      tag = release;
      digest = "sha256:1789cb9924bde095461d6d1f4543deefa5929aaff7808a86f4b8f0f275a60b91";
      description = "Image of valkey-server and the Sentinel sidecar.";
    };

    replicas = lib.mkOption {
      type = lib.types.ints.positive;
      defaultText = lib.literalMD "3 with Sentinel, else 1";
      description = "Pods of the StatefulSet. Standalone Valkey runs one; with Sentinel, one is the primary and the others replicate it.";
    };

    sentinel = {
      enabled = lib.mkOption {
        type = lib.types.bool;
        default = kix.availability.atLeast "node" availability;
        defaultText = lib.literalMD "true from availability level `node` up";
        description = "Run a Sentinel sidecar in every pod, so a replica takes over when the primary is lost.";
      };
      quorum = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2;
        description = "Sentinels that must agree the primary is down before a failover starts (the quorum of `sentinel monitor`).";
      };
      primarySettings = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.nullOr (
            lib.types.oneOf [
              lib.types.int
              conf.lineStr
            ]
          )
        );
        default = { };
        example = {
          down-after-milliseconds = 5000;
        };
        description = ''
          Sentinel settings for the monitored primary, rendered as
          `sentinel <key> primary <value>`. They apply over the built-ins
          `down-after-milliseconds = 3000`, `failover-timeout = 10000`, and
          `parallel-syncs = 1`; null drops one. Keys are lower case, and
          values have no line breaks.
        '';
      };
      resources = kix.options.resources {
        requests = {
          cpu = "50m";
          memory = "64Mi";
        };
        limits = {
          cpu = "250m";
          memory = "128Mi";
        };
      };
    };

    settings = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.nullOr (
          lib.types.oneOf [
            conf.lineStr
            lib.types.int
            lib.types.bool
            (lib.types.listOf conf.lineStr)
          ]
        )
      );
      default = { };
      example = {
        maxmemory-policy = "allkeys-lru";
        save = [
          "900 1"
          "300 10"
        ];
      };
      description = ''
        valkey.conf directives over the built-ins `appendonly = "yes"` and
        `maxmemory`, which is 70% of `resources.limits.memory` when that is
        set. A bool renders yes or no, a list one line per element, and null
        drops a built-in. Keys are lower case, and values have no line
        breaks. The directives the package owns (`port`, `bind`, the
        password and replication user, replication, `dir`, `include`,
        `user`, `aclfile`, `daemonize`, `rename-command`) are refused.
      '';
    };

    storage = {
      size = lib.mkOption {
        type = kix.types.quantity;
        default = "8Gi";
        description = "Volume requested for each pod, holding the AOF and RDB files.";
      };
      storageClassName = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "StorageClass of the volumes. Null takes the class from the storageClasses dependency, or with none the cluster default.";
      };
    };

    resources = kix.options.resources {
      requests = {
        cpu = "250m";
        memory = "512Mi";
      };
      limits = {
        cpu = "1";
        memory = "512Mi";
      };
      description = "Resources of the valkey container. `limits.memory` also sets the built-in `maxmemory`.";
    };

    metrics = kix.options.monitor // {
      enabled = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Run the redis_exporter sidecar, a metrics Service, a
          ServiceMonitor, and alerts when the cluster has a prometheus
          provider. The sidecar is part of the pod template, so adding the
          first prometheus provider, or turning this off, restarts every
          pod; a standalone instance is down while its pod restarts.
        '';
      };
      extraArgs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "--include-system-metrics" ];
        description = "Flags appended to the exporter's command line. The package owns the flags for the address, credentials, listen address, and metrics path. It turns the exporter's `/scrape` endpoint off; `--disable-scrape-endpoint=false` turns it on.";
      };
      image = kix.options.image {
        repository = "docker.io/oliver006/redis_exporter";
        tag = "v1.100.0";
        digest = "sha256:726d1dfe7f19aba7118541081a4991e367f6e6fda012756ab3cea3a3a9852ea9";
        description = "Image of the metrics exporter sidecar.";
      };
      resources = kix.options.resources {
        requests = {
          cpu = "50m";
          memory = "64Mi";
        };
        # A scrape needs a short burst of CPU. At 250m the exporter spent
        # 30% of its periods throttled, which raised CPUThrottlingHigh.
        limits = {
          cpu = "1";
          memory = "128Mi";
        };
      };
    };
  };

  config =
    { config, ... }:
    {
      replicas = lib.mkDefault (if config.sentinel.enabled then 3 else 1);
    };

  build = [
    (
      {
        self,
        config,
        valkeyPassword,
        storageClasses ? null,
        prometheus ? null,
        ...
      }:
      let
        sentinel = config.sentinel.enabled;
        scrape = config.metrics.enabled && prometheus != null;

        password = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "valkeyPassword";
          dep = valkeyPassword;
          keys = [ "password" ];
        };
        passwordRef = password.out.keyRef "password";
        # While the password changes, the pods accept a second one.
        secondPasswordRef =
          if builtins.elem "second-password" password.out.keys then
            password.out.keyRef "second-password"
          else
            null;

        storageClassName = kix.storage.classNameFor config.storage.storageClassName storageClasses;

        maxmemory = conf.maxmemoryFor (config.resources.limits.memory or null);

        valkeyDirectives = conf.overlay (
          {
            appendonly = "yes";
          }
          // lib.optionalAttrs (maxmemory != null) { inherit maxmemory; }
        ) config.settings;

        primaryDirectives = conf.overlay {
          client-reconfig-script = "/opt/valkey/remember.sh";
          down-after-milliseconds = 3000;
          failover-timeout = 10000;
          parallel-syncs = 1;
        } config.sentinel.primarySettings;

        refused =
          conf.refusals "settings" (conf.reservedSettings ports.valkey) config.settings
          ++
            conf.refusals "sentinel.primarySettings" conf.reservedPrimarySettings
              config.sentinel.primarySettings;

        valkeyConf = if refused != [ ] then scope.fail refused else conf.render lib.id valkeyDirectives;

        sentinelConf = conf.render (k: "sentinel ${k} ${primarySet}") primaryDirectives;

        podName.valueFrom.fieldRef.fieldPath = "metadata.name";

        # Sentinel topology only: what the scripts need to find their peers.
        topologyEnv = lib.optionalAttrs sentinel {
          HEADLESS_FQDN = self.headlessService.out.fqdn;
          VALKEY_REPLICAS = toString config.replicas;
          PRIMARY_SET = primarySet;
          POD_IP.valueFrom.fieldRef.fieldPath = "status.podIP";
        };

        portEnv = {
          VALKEY_PORT = toString ports.valkey;
          SENTINEL_PORT = toString ports.sentinel;
        };

        # The scripts and configuration files, as this pod started with them.
        # Kubernetes updates the files of a mounted ConfigMap in running pods
        # too. A pod that an upgrade has not replaced yet would then run probes
        # that expect what the start scripts of the new version do.
        filesVolume =
          mount:
          kix.mount.emptyDir (
            {
              name = "files";
              mountPath = "/opt/valkey";
              sizeLimit = "1Mi";
            }
            // mount
          );

        # Copies them once. A restart of the node runs this again in the same pod.
        # `sync`, or a power loss could leave the mark and lose the files.
        filesContainer = {
          name = "files";
          image = kix.image.ref config.image;
          imagePullPolicy = config.image.pullPolicy;
          command = [
            "sh"
            "-c"
            "[ -e /opt/valkey/copied ] || { cp -f /files/* /opt/valkey/ && sync /opt/valkey/* && touch /opt/valkey/copied; }"
          ];
          inherit (config) resources;
          securityContext = hardening;
        };

        valkeyContainer = {
          name = "valkey";
          image = kix.image.ref config.image;
          imagePullPolicy = config.image.pullPolicy;
          command = [ "/opt/valkey/start-valkey.sh" ];
          ports = [ (kix.port "valkey" ports.valkey) ];
          # valkey-cli, which the scripts and probes run, reads the password
          # from REDISCLI_AUTH.
          env = kix.mkEnvVars (
            portEnv
            // topologyEnv
            // {
              REDISCLI_AUTH = passwordRef;
              SECOND_PASSWORD = secondPasswordRef;
              POD_NAME = podName;
              SENTINEL_ENABLED = if sentinel then "yes" else "no";
            }
          );
          inherit (config) resources;
          livenessProbe = execProbe "liveness" // {
            periodSeconds = 10;
            timeoutSeconds = 5;
            failureThreshold = 6;
          };
          readinessProbe = execProbe "readiness" // {
            periodSeconds = 5;
            timeoutSeconds = 3;
            failureThreshold = 3;
          };
          securityContext = hardening;
          volumeMounts = [
            {
              name = "data";
              mountPath = "/data";
            }
          ];
        }
        // lib.optionalAttrs sentinel {
          lifecycle.preStop.exec.command = [
            "/opt/valkey/prestop.sh"
            "valkey"
          ];
        };

        # Creates the /etc/hosts that the other two containers mount. The mount
        # is one file, so the file has to exist before they start.
        hostsContainer = {
          name = "hosts";
          image = kix.image.ref config.image;
          imagePullPolicy = config.image.pullPolicy;
          command = [ "/opt/valkey/write-hosts.sh" ];
          env = kix.mkEnvVars (
            portEnv
            // topologyEnv
            // {
              POD_NAME = podName;
              HOSTS = "/hosts/hosts";
            }
          );
          inherit (config.sentinel) resources;
          securityContext = hardening;
        };

        hostsVolume =
          mount:
          kix.mount.emptyDir (
            {
              name = "hosts";
              sizeLimit = "1Mi";
            }
            // mount
          );
        # The kubelet writes no /etc/hosts of its own into a container that
        # mounts one.
        etcHosts = {
          mountPath = "/etc/hosts";
          subPath = "hosts";
        };

        sentinelContainer = {
          name = "sentinel";
          image = kix.image.ref config.image;
          imagePullPolicy = config.image.pullPolicy;
          command = [ "/opt/valkey/start-sentinel.sh" ];
          ports = [ (kix.port "sentinel" ports.sentinel) ];
          env = kix.mkEnvVars (
            portEnv
            // topologyEnv
            // {
              VALKEY_PASSWORD = passwordRef;
              SECOND_PASSWORD = secondPasswordRef;
              POD_NAME = podName;
              SENTINEL_QUORUM = toString config.sentinel.quorum;
            }
          );
          inherit (config.sentinel) resources;
          livenessProbe = execProbe "sentinel" // {
            periodSeconds = 10;
            timeoutSeconds = 5;
            failureThreshold = 6;
          };
          readinessProbe = execProbe "joined" // {
            periodSeconds = 5;
            # The probe asks every pod's Sentinel in turn, up to 3s each.
            timeoutSeconds = 3 * config.replicas + 1;
            failureThreshold = 3;
          };
          lifecycle.preStop.exec.command = [
            "/opt/valkey/prestop.sh"
            "sentinel"
          ];
          securityContext = hardening;
          volumeMounts = [
            {
              name = "data";
              mountPath = "/data";
            }
          ];
        };

        # The exporter serves only its own pod's metrics. Go's flag package,
        # which it uses, takes the last value of a flag, so metrics.extraArgs
        # can turn `/scrape` on again.
        exporterDefaults = [ "--disable-scrape-endpoint" ];
        exporterArgs = kix.mergeArgs {
          inherit scope;
          parser = "go";
          option = "metrics.extraArgs";
          args = [
            {
              names = [ "--redis.addr" ];
              reason = "the exporter scrapes the valkey-server container in the same pod.";
            }
            {
              names = [
                "--redis.user"
                "--redis.password"
                "--redis.password-file"
              ];
              from = "the valkeyPassword secret dependency";
              fix = "Remove it from metrics.extraArgs. To change the password, update the Secret wired to deps.valkeyPassword.";
            }
            {
              names = [ "--web.listen-address" ];
              reason = "the metrics Service and probes use port ${toString ports.metrics}.";
            }
            {
              names = [ "--web.telemetry-path" ];
              reason = "the ServiceMonitor scrapes /metrics.";
            }
          ];
        } config.metrics.extraArgs;

        metricsContainer = {
          name = "metrics";
          image = kix.image.ref config.metrics.image;
          imagePullPolicy = config.metrics.image.pullPolicy;
          env = kix.mkEnvVars {
            REDIS_ADDR = "redis://localhost:${toString ports.valkey}";
            REDIS_PASSWORD = passwordRef;
          };
          ports = [ (kix.port "metrics" ports.metrics) ];
          inherit (config.metrics) resources;
          livenessProbe.httpGet = {
            path = "/health";
            port = ports.metrics;
          };
          readinessProbe.httpGet = {
            path = "/health";
            port = ports.metrics;
          };
          securityContext = hardening;
        }
        // {
          args = exporterDefaults ++ lib.subtractLists exporterDefaults exporterArgs;
        };

        valkeyPort = {
          name = "valkey";
          port = ports.valkey;
          targetPort = ports.valkey;
          protocol = "TCP";
        };
        sentinelPort = {
          name = "sentinel";
          port = ports.sentinel;
          targetPort = ports.sentinel;
          protocol = "TCP";
        };
        servicePorts = [ valkeyPort ] ++ lib.optional sentinel sentinelPort;
      in
      {
        configMap = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-files";
          data = {
            "valkey.conf" = valkeyConf;
            "lib.sh" = builtins.readFile ./scripts/lib.sh;
            "start-valkey.sh" = builtins.readFile ./scripts/start-valkey.sh;
            "probe.sh" = builtins.readFile ./scripts/probe.sh;
          }
          // lib.optionalAttrs sentinel {
            "sentinel.conf" = sentinelConf;
            "start-sentinel.sh" = builtins.readFile ./scripts/start-sentinel.sh;
            "prestop.sh" = builtins.readFile ./scripts/prestop.sh;
            "remember.sh" = builtins.readFile ./scripts/remember.sh;
            "write-hosts.sh" = builtins.readFile ./scripts/write-hosts.sh;
          };
        };

        statefulSet =
          {
            inherit name;
            # A Valkey release refuses an RDB file in a newer format than its
            # own (RDB_VERSION in src/rdb.h upstream).
            dataVersion = kix.image.minorVersion config.image;
            spec = {
              headlessService = self.headlessService;
              replicas = if sentinel then config.replicas else 1;
              # With Sentinel, valkey-server starts once more than half of the
              # pods have told which one is the primary, so the pods must start
              # together. A rolling update still restarts one pod at a time.
              podManagementPolicy = if sentinel then "Parallel" else "OrderedReady";
              updateStrategy.type = "RollingUpdate";
              selector.matchLabels = scope.selectorLabels;
              template = {
                # A secret-ref has no contentHash, so a rotation of that
                # Secret does not roll the pods.
                metadata.annotations = kix.checksums {
                  inherit (self) configMap;
                  valkeyPassword = password;
                };
                spec = {
                  automountServiceAccountToken = false;
                  # The scripts read only the variables the package sets;
                  # service links would add several for every Service in the
                  # namespace.
                  enableServiceLinks = false;
                  terminationGracePeriodSeconds = 30;
                  # The image's `valkey` user.
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 999;
                    runAsGroup = 999;
                    fsGroup = 999;
                    fsGroupChangePolicy = "OnRootMismatch";
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    valkeyContainer
                  ]
                  ++ lib.optional sentinel sentinelContainer
                  ++ lib.optional scrape metricsContainer;
                }
                // {
                  initContainers = [ filesContainer ] ++ lib.optional sentinel hostsContainer;
                };
              };
              volumeClaimTemplates = [
                {
                  metadata.name = "data";
                  spec = {
                    accessModes = [ "ReadWriteOnce" ];
                    resources.requests.storage = toString config.storage.size;
                  }
                  // lib.optionalAttrs (storageClassName != null) { inherit storageClassName; };
                }
              ];
            };
          }
          // lib.optionalAttrs (!sentinel) {
            availability = {
              max = "none";
              reason = "With `sentinel.enabled = false`, Valkey runs as a single standalone server without replication or failover. Set `sentinel.enabled = true` to run a primary with replicas and Sentinel failover.";
            };
          }
          |> kix.withMountsOn "files" [
            (kix.mount.configMap self.configMap {
              name = "config";
              mountPath = "/files";
              readOnly = true;
              # The copies keep this mode, and the scripts are run.
              defaultMode = 365; # 0555
            })
            (filesVolume { })
          ]
          |> kix.withMountsOn "valkey" [
            (filesVolume { readOnly = true; })
            # The runtime valkey.conf, which holds the password.
            (kix.mount.emptyDir {
              name = "run";
              mountPath = "/run/valkey";
              medium = "Memory";
              sizeLimit = "1Mi";
            })
          ]
          |> (
            if sentinel then
              workload:
              workload
              |> kix.withMountsOn "hosts" [
                (filesVolume { readOnly = true; })
                (hostsVolume { mountPath = "/hosts"; })
              ]
              |> kix.withMountsOn "valkey" [ (hostsVolume (etcHosts // { readOnly = true; })) ]
              |> kix.withMountsOn "sentinel" [
                (filesVolume { readOnly = true; })
                (hostsVolume etcHosts)
                # sentinel.conf, which Sentinel rewrites as its state changes
                # and which holds the password.
                (kix.mount.emptyDir {
                  name = "sentinel";
                  mountPath = "/sentinel";
                  medium = "Memory";
                  sizeLimit = "1Mi";
                })
              ]
            else
              lib.id
          )
          |> scope.mkStatefulSet;

        # With Sentinel the start scripts read this Service's `out.fqdn`, so
        # it is applied before the StatefulSet and selects through
        # `rawSelector`; `out.selector` would recurse. It publishes unready
        # addresses so a starting pod resolves its peers.
        headlessService =
          if sentinel then
            scope.mkResource {
              apiVersion = "v1";
              kind = "Service";
              name = "${name}-headless";
              labels."app.kubernetes.io/component" = "headless";
              spec = {
                clusterIP = "None";
                publishNotReadyAddresses = true;
                selector = self.statefulSet.rawSelector;
                ports = servicePorts;
              };
            }
          else
            self.statefulSet
            |> kix.service.fromWorkload {
              name = "${name}-headless";
              labels."app.kubernetes.io/component" = "headless";
              spec.clusterIP = "None";
              ports = servicePorts;
            }
            |> scope.mkResource;

        # Every pod, replicas included, so a writer under Sentinel asks
        # Sentinel for the primary.
        mainService =
          self.statefulSet
          |> kix.service.fromWorkload {
            inherit name;
            labels."app.kubernetes.io/component" = "server";
            ports = servicePorts;
            outputs.port = toString ports.valkey;
          }
          |> scope.mkResource;

        metricsService =
          if scrape then
            self.statefulSet
            |> kix.service.fromWorkload {
              name = "${name}-metrics";
              labels."app.kubernetes.io/component" = "metrics";
              ports = [
                {
                  name = "metrics";
                  port = ports.metrics;
                  targetPort = ports.metrics;
                  protocol = "TCP";
                }
              ];
            }
            |> scope.mkResource
          else
            null;

        root = {
          resource = self.mainService;
          out = kix.contracts.redis.check scope ({
            host = self.mainService.out.fqdn;
            port = toString ports.valkey;
            credentials = password;
            tls = false;
            version = kix.image.version config.image;
            sentinel =
              if sentinel then
                {
                  port = toString ports.sentinel;
                  inherit primarySet;
                }
              else
                null;
          });
          # Parts the root Service does not reference itself; `requires`
          # keeps them in the build.
          requires = [
            self.headlessService
            self.metricsService
          ];
        };
      }
    )

    # kix.monitor reads `scope`, `lib`, and `prometheus` from the arguments
    # it is called with, so they are declared here for the build to pass
    # them. It renders the alerts only when the metrics Service exists.
    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      kix.monitor {
        service = "metricsService";
        port = "metrics";
        alerts =
          let
            sel = ''namespace="${scope.namespaceName}", service="${self.metricsService.out.name}"'';
            instance = "Valkey ${scope.namespaceName}/${name}";
          in
          {
            ValkeyDown = {
              expr = "redis_up{${sel}} == 0";
              "for" = "1m";
              severity = "critical";
              summary = "${instance} is down";
              description = "The exporter in pod {{ $labels.pod }} cannot reach valkey-server.";
            };
            ValkeyMetricsAbsent = {
              expr = "absent(redis_up{${sel}})";
              "for" = "5m";
              severity = "critical";
              summary = "${instance} reports no metrics";
              description = "No ${instance} exporter has been scraped for 5 minutes: its pods are Pending or gone, or Prometheus cannot reach them.";
            };
            ValkeyRejectedConnections = {
              expr = "increase(redis_rejected_connections_total{${sel}}[5m]) > 0";
              "for" = "5m";
              severity = "warning";
              summary = "${instance} rejects connections";
              description = "Pod {{ $labels.pod }} rejected client connections in the last 5 minutes, usually at the maxclients limit.";
            };
            ValkeyMemoryNearLimit = {
              expr = "redis_memory_used_bytes{${sel}} / redis_memory_max_bytes{${sel}} > 0.9 and redis_memory_max_bytes{${sel}} > 0";
              "for" = "10m";
              severity = "warning";
              summary = "${instance} is near maxmemory";
              description = "Pod {{ $labels.pod }} uses {{ $value | humanizePercentage }} of maxmemory; with the noeviction policy, writes fail when it is full.";
            };
          }
          // lib.optionalAttrs config.sentinel.enabled {
            ValkeyReplicasMissing = {
              expr = "max by (namespace, service) (redis_connected_slaves{${sel}}) < ${toString (config.replicas - 1)}";
              "for" = "5m";
              severity = "warning";
              summary = "${instance} has fewer replicas than pods";
              description = "The primary has {{ $value }} connected replicas, below the ${toString (config.replicas - 1)} the StatefulSet runs.";
            };
            # The primary counts a replica that is in the middle of a full copy
            # as connected. The replica itself reports its link as up only
            # when it has all the data.
            ValkeyReplicaOutOfSync = {
              expr = "redis_master_link_up{${sel}} == 0";
              "for" = "5m";
              severity = "warning";
              summary = "${instance} has a replica that does not follow the primary";
              description = "Replica {{ $labels.pod }} has not been in sync with the primary for 5 minutes, so it may lack recent writes. Either it cannot reach the primary, or its full copy of the data takes long or keeps starting again. Read its log: `kubectl logs -n ${scope.namespaceName} {{ $labels.pod }} -c valkey`.";
            };
            # count() over no series is empty, so absent() supplies a zero,
            # with the namespace and service labels, when no pod is primary.
            ValkeyPrimaryCount = {
              expr = ''(count by (namespace, service) (redis_instance_info{${sel}, role="master"}) or absent(redis_instance_info{${sel}, role="master"}) * 0) != 1'';
              "for" = "2m";
              severity = "critical";
              summary = "${instance} does not have exactly one primary";
              description = "{{ $value }} pods report the primary role.";
            };
          };
      } args
    )
  ];
}
