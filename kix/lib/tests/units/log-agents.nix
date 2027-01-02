# Tests for kix/packages/experimental/loki-logs, kix/packages/experimental/clickhouse-logs and the
# Vector agent they share (clickhouse-logs/vector-agent.nix): the locked
# `settings` paths, the refused flags and env variables, the deps.loki
# guard, the monitoring module's lokiLogs guard, the priorityClass
# dependency, and the one-letter flags kix.mergeArgs refuses. loki-logs runs
# in namespace `logs` next to a loki instance, clickhouse-logs in `chlogs`.
#
# builtins.tryEval drops the text of a `throw`. To read a refusal's message,
# `caught` loads a file through builtins.scopedImport with `throw` bound to
# a function that returns `{ thrown = <message>; }`, and so does the
# `kix.fail` they call (see caught.nix). The packages are loaded
# that way and given a kix whose mergeGuarded, mergeArgs and mergeEnv come
# from their vocab files loaded the same way, so a refusal renders its
# message into the manifests: the ConfigMap's vector.yaml becomes
# `{ "thrown": ... }`, a refused argument list becomes one `refused: ...`
# argument, and refused env becomes a `REFUSED` variable. Each refusal is
# also checked with evalFails against the unmodified packages.

{
  lib,
  eval,
  kixlib,
  kixKeys,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  storageClassImport,
  prometheusStub,
  mkClusterCaught,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };
  caught = helpers.caughtSentences;

  compose =
    caught ../../vocab/args.nix { inherit lib; }
    // caught ../../vocab/container-env.nix { inherit lib; }
    // caught ../../vocab/merge-guarded.nix { inherit lib; };
  renderingKix = {
    mergeGuarded = compose.mergeGuarded;
    mergeArgs =
      args: extraArgs:
      let
        r = compose.mergeArgs args extraArgs;
      in
      if builtins.isAttrs r then [ "refused: ${r.thrown}" ] else r;
    mergeEnv =
      args: env:
      let
        r = compose.mergeEnv args env;
      in
      if r ? thrown then { REFUSED = r.thrown; } else r;
  };
  # The package in `dir`, with its own throws and the three kix helpers
  # above rendering their messages. `scope.fail` still throws, so a cluster
  # that builds it with `rendered = true` uses `evalCaught`.
  rendering =
    dir:
    {
      scope,
      lib,
      kix,
    }:
    caught dir {
      inherit scope lib;
      kix = kix // renderingKix;
    };

  lokiLogsDir = ../../../packages/experimental/loki-logs;
  clickhouseLogsDir = ../../../packages/experimental/clickhouse-logs;
  lokiLogsPackage = import lokiLogsDir;

  # What the Vector agent's DaemonSet mounts from the node: the pod logs,
  # and its own data folder under /var/lib/vector.
  vectorApproval.hostPath = [
    "/var/log"
    {
      path = "/var/lib/vector";
      write = true;
    }
  ];
  # vectorApproval, plus the journal and audit log directories a test
  # moves outside /var/log, which the /var/log approval does not cover.
  approvalFor =
    config:
    let
      hostAuth = config.hostAuth or { };
      audit = config.apiServerAudit or { };
      dirs =
        lib.optional (hostAuth.enabled or false && hostAuth ? journalDirectory) hostAuth.journalDirectory
        ++ lib.optional (audit.enabled or false && audit ? path) (dirOf audit.path);
      outside = dir: dir != "/var/log" && !(lib.hasPrefix "/var/log/" dir);
    in
    {
      hostPath = vectorApproval.hostPath ++ builtins.filter outside dirs;
    };
  clickhouseLogsPackage = import clickhouseLogsDir;
  pvcPackage = import ../../../packages/stable/persistent-volume-claim;
  secretPackage = import ../../../packages/stable/secret;

  # loki-logs in `logs` with a loki to ship to. `loki` replaces the loki
  # instance's package, `instance` is merged into loki-logs' instance,
  # `extra` adds instances to the namespace, and `cluster` is merged into
  # the cluster definition.
  lokiLogsCluster =
    {
      package ? lokiLogsPackage,
      rendered ? false,
      config ? { },
      loki ? import ../../../packages/experimental/loki,
      instance ? { },
      extra ? { },
      cluster ? { },
    }:
    (if rendered then mkClusterCaught else mkCluster) [
      cluster
      {
        instances.logs = {
          loki.package = loki;
          storage = {
            package = pvcPackage;
            config = {
              size = "1Gi";
              storageClassName = "standard";
            };
          };
          standard-class = storageClassImport "standard";
          loki-logs = {
            inherit package config;
            approve = approvalFor config;
          }
          // instance;
        }
        // extra;
      }
    ];

  clickhouseLogsCluster =
    {
      package ? clickhouseLogsPackage,
      rendered ? false,
      config ? { },
    }:
    (if rendered then mkClusterCaught else mkCluster) [
      (
        { ref, ... }:
        {
          instances.chlogs = {
            clickhouse.package = import ../../../packages/experimental/clickhouse;
            storage = {
              package = pvcPackage;
              config = {
                size = "1Gi";
                storageClassName = "standard";
              };
            };
            standard-class = storageClassImport "standard";
            credentials = {
              package = secretPackage;
              aliases = [ "credentials" ];
              config.stringData.password = "password";
            };
            clickhouse-database = {
              package = import ../../../packages/experimental/clickhouse-database;
              deps.password = ref.chlogs.clickhouse-database-password;
            };
            clickhouse-database-password = {
              package = secretPackage;
              config = {
                source = ./log-agents.nix;
                keys = [ "password" ];
              };
            };
            clickhouse-logs = {
              inherit package config;
              approve = vectorApproval;
            };
          };
        }
      )
    ];

  vectorConfigOf =
    name: cluster:
    builtins.fromJSON
      (byName "${name}-config" (ofKind "ConfigMap" (manifests cluster))).data."vector.yaml";
  daemonSetOf = name: cluster: byName name (ofKind "DaemonSet" (manifests cluster));
  containerOf = name: cluster: builtins.head (daemonSetOf name cluster).spec.template.spec.containers;

  # The message `config` makes the package refuse, read from the rendering
  # package, or null when the rendering package accepts it.
  lokiLogsRefusal =
    config:
    let
      cluster = lokiLogsCluster {
        package = rendering lokiLogsDir;
        rendered = true;
        inherit config;
      };
      container = containerOf "loki-logs" cluster;
      # Every agent's settings, the host agents' only when they render.
      configMaps = ofKind "ConfigMap" (manifests cluster);
      thrown = lib.findFirst (s: s ? thrown) null (
        map (cm: builtins.fromJSON cm.data."vector.yaml") (
          builtins.filter (cm: cm != null) (
            map (n: byName n configMaps) [
              "loki-logs-config"
              "loki-logs-host-auth-config"
              "loki-logs-audit-config"
            ]
          )
        )
      );
      refusedArg = lib.findFirst (lib.hasPrefix "refused: ") null container.args;
      refusedEnv = lib.findFirst (e: e.name == "REFUSED") null container.env;
    in
    if thrown != null then
      thrown.thrown
    else if refusedArg != null then
      lib.removePrefix "refused: " refusedArg
    else if refusedEnv != null then
      refusedEnv.value
    else
      null;

  # True when `config` fails to build with the unmodified package and the
  # rendered refusal contains every fragment.
  lokiLogsRefuses =
    fragments: config:
    let
      message = lokiLogsRefusal config;
    in
    evalFails (lokiLogsCluster {
      inherit config;
    })
    && message != null
    && builtins.all (f: lib.hasInfix f message) fragments;

  clickhouseLogsRefuses =
    fragments: config:
    let
      settings = vectorConfigOf "clickhouse-logs" (clickhouseLogsCluster {
        package = rendering clickhouseLogsDir;
        rendered = true;
        inherit config;
      });
    in
    evalFails (clickhouseLogsCluster {
      inherit config;
    })
    && settings ? thrown
    && builtins.all (f: lib.hasInfix f settings.thrown) fragments;

  # Both packages that run the shared agent.
  bothPackages = [
    {
      name = "loki-logs";
      cluster = config: lokiLogsCluster { inherit config; };
      sink = "loki";
      uses = [ ];
    }
    {
      name = "clickhouse-logs";
      cluster = config: clickhouseLogsCluster { inherit config; };
      sink = "clickhouse";
      uses = [ "pod_labels" ];
    }
  ];
  # The fields without an upper bound that Vector attaches to each line, as
  # `{ <field> = <whether it is attached>; }`.
  attachedOf =
    name: cluster:
    let
      source = (vectorConfigOf name cluster).sources.kubernetes_logs;
      attached = option: field: (source.${option}.${field} or "on") != "";
    in
    {
      pod_labels = attached "pod_annotation_fields" "pod_labels";
      pod_annotations = attached "pod_annotation_fields" "pod_annotations";
      namespace_labels = attached "namespace_annotation_fields" "namespace_labels";
      namespace_annotations = attached "namespace_annotation_fields" "namespace_annotations";
      node_labels = attached "node_annotation_fields" "node_labels";
    };
  attachedNames = attached: builtins.attrNames (lib.filterAttrs (_: on: on) attached);
  threadsOf =
    container: (lib.findFirst (e: e.name == "VECTOR_THREADS") { value = null; } container.env).value;

  lockedMessage = what: "settings overrides ${what}, which this package sets itself.";
in
{
  # Vector starts a thread for each processor of the node by itself, and each
  # one holds up to 1,000 lines in memory. The container's limit decides.
  log-agents-threads-follow-the-cpu-limit =
    let
      threads = p: config: threadsOf (containerOf p.name (p.cluster config));
      limit = cpu: { resources.limits.cpu = cpu; };
      got = map (p: {
        default = threads p { };
        whole = threads p (limit "2");
        part = threads p (limit "2500m");
        none = threads p (limit null);
        chosen = threads p { env.VECTOR_THREADS = "6"; };
      }) bothPackages;
      want = {
        default = "1";
        whole = "2";
        part = "3";
        none = "2";
        chosen = "6";
      };
    in
    lib.all (g: g == want) got || throw (builtins.toJSON got);

  # The host agents run the same program.
  log-agents-host-agents-limit-threads-and-rollout =
    let
      cluster = lokiLogsCluster {
        config = {
          hostAuth.enabled = true;
          apiServerAudit = {
            enabled = true;
            path = "/var/log/kubernetes/audit/audit.log";
          };
        };
      };
      wrong =
        builtins.filter
          (
            name:
            threadsOf (containerOf name cluster) != "1" || (daemonSetOf name cluster).spec.minReadySeconds != 45
          )
          [
            "loki-logs"
            "loki-logs-host-auth"
            "loki-logs-audit"
          ];
    in
    wrong == [ ] || throw (toString wrong);

  # A pod that dies soon after its start must not count as ready, and a deploy
  # must not take a minute for each node.
  log-agents-rollout-waits-and-goes-in-parts =
    let
      specs = map (p: (daemonSetOf p.name (p.cluster { })).spec) bothPackages;
    in
    lib.all (s: s.minReadySeconds == 45 && s.updateStrategy.rollingUpdate.maxUnavailable == "50%") specs
    || throw (builtins.toJSON (map (s: removeAttrs s [ "template" ]) specs));

  log-agents-attach-only-what-the-package-reads =
    let
      wrong = builtins.filter (
        p: attachedNames (attachedOf p.name (p.cluster { })) != p.uses
      ) bothPackages;
    in
    wrong == [ ] || throw (toString (map (p: p.name) wrong));

  # A field that `settings` names anywhere stays attached: in a Loki label, in
  # a remap program, or as the source's own option.
  log-agents-attach-what-settings-name =
    let
      names = p: settings: attachedNames (attachedOf p.name (p.cluster { inherit settings; }));
      extra = field: p: lib.sort lib.lessThan (lib.unique (p.uses ++ [ field ]));
      cases = p: [
        (
          names p {
            transforms.team = {
              type = "remap";
              inputs = [ "kubernetes_logs" ];
              source = ".team = .kubernetes.node_labels.team";
            };
          } == extra "node_labels" p
        )
        (
          names p {
            sources.kubernetes_logs.namespace_annotation_fields.namespace_labels = ".kubernetes.namespace_labels";
          } == extra "namespace_labels" p
        )
      ];
      label = names (builtins.head bothPackages) {
        sinks.loki.labels.app = "{{ kubernetes.pod_labels.app }}";
      };
      # A sink that sends the whole event names no field, so it gets none until
      # `settings` switches one on.
      wholeEvent = {
        sinks.archive = {
          type = "http";
          inputs = [ "kubernetes_logs" ];
          uri = "http://archive.example.net";
          encoding.codec = "json";
        };
      };
      sends = names (builtins.head bothPackages) wholeEvent;
      sendsLabels = names (builtins.head bothPackages) (
        wholeEvent
        // {
          sources.kubernetes_logs.pod_annotation_fields.pod_labels = ".kubernetes.pod_labels";
        }
      );
    in
    lib.all (p: lib.all (ok: ok) (cases p)) bothPackages
    && label == [ "pod_labels" ]
    && sends == [ ]
    && sendsLabels == [ "pod_labels" ];

  # The default instance pushes to the loki instance's out.serviceUrl,
  # mounts its config where --config points, and names its ClusterRole and
  # read-position directory `<namespace>.<instance>`.
  log-agents-loki-logs-default =
    let
      cluster = lokiLogsCluster { };
      ms = manifests cluster;
      settings = vectorConfigOf "loki-logs" cluster;
      ds = daemonSetOf "loki-logs" cluster;
      container = builtins.head ds.spec.template.spec.containers;
      dataVolume = lib.findFirst (v: v.name == "data") null ds.spec.template.spec.volumes;
      configMount = lib.findFirst (
        m: lib.hasPrefix "/etc/vector" m.mountPath
      ) null container.volumeMounts;
    in
    (
      settings.sinks.loki.endpoint == cluster.instances.logs.loki.out.serviceUrl
      && settings.sources.kubernetes_logs.ignore_older_secs == 518400
      &&
        container.args == [
          "--config"
          "/etc/vector/vector.yaml"
        ]
      && configMount.mountPath == "/etc/vector"
      && dataVolume.hostPath.path == "/var/lib/vector/logs.loki-logs"
      && byName "logs.loki-logs" (ofKind "ClusterRole" ms) != null
      && !(ds.spec.template.spec ? priorityClassName)
      && ds.metadata.labels."app.kubernetes.io/name" or "loki-logs" == "loki-logs"
    )
    || throw "loki-logs default: ${builtins.toJSON { inherit settings container dataVolume; }}";

  # Each locked loki-logs settings path is refused, also when an ancestor
  # is replaced. The keys next to the locked leaves stay open.
  log-agents-loki-logs-locked-settings =
    let
      accepted = vectorConfigOf "loki-logs" (lokiLogsCluster {
        config.settings = {
          sinks.metrics.flush_period_secs = 30;
          sources.internal_metrics.scrape_interval_secs = 5;
          sinks.loki.labels.stream = null;
          sinks.loki.tenant_id = "a";
        };
      });
    in
    (
      lokiLogsRefuses [ (lockedMessage "sinks.loki.endpoint") ] {
        settings.sinks.loki.endpoint = "http://x:1";
      }
      && lokiLogsRefuses [ (lockedMessage "sinks.loki.type") ] {
        settings.sinks.loki.type = "http";
      }
      && lokiLogsRefuses [ (lockedMessage "sinks.metrics.address") ] {
        settings.sinks.metrics.address = "0.0.0.0:9000";
      }
      && lokiLogsRefuses [ (lockedMessage "sinks.metrics.inputs") ] {
        settings.sinks.metrics.inputs = [ ];
      }
      && lokiLogsRefuses [ (lockedMessage "data_dir") ] {
        settings.data_dir = "/tmp";
      }
      && lokiLogsRefuses [
        (lockedMessage "sources.internal_metrics.type (replaced by `sources.internal_metrics = null`)")
      ] { settings.sources.internal_metrics = null; }
      && lokiLogsRefuses [ "settings overrides sinks.loki.type (replaced by `sinks.loki = null`)" ] {
        settings.sinks.loki = null;
      }
      && accepted.sinks.metrics.flush_period_secs == 30
      && accepted.sources.internal_metrics.scrape_interval_secs == 5
      && accepted.sinks.loki.tenant_id == "a"
      && !(accepted.sinks.loki.labels ? stream)
    )
    || throw "loki-logs locked settings: ${
      builtins.toJSON {
        endpoint = lokiLogsRefusal { settings.sinks.loki.endpoint = "http://x:1"; };
        internalMetrics = lokiLogsRefusal { settings.sources.internal_metrics = null; };
        inherit accepted;
      }
    }";

  # `sinks = null` replaces every locked sink path, and the message lists
  # each of them.
  log-agents-loki-logs-sinks-null =
    let
      message = lokiLogsRefusal { settings.sinks = null; };
    in
    lokiLogsRefuses [
      "settings overrides "
      "sinks.metrics.type (replaced by `sinks = null`)"
      "sinks.metrics.address (replaced by `sinks = null`)"
      "sinks.loki.endpoint (replaced by `sinks = null`)"
    ] { settings.sinks = null; }
    || throw "loki-logs sinks = null: ${builtins.toJSON message}";

  # Vector's config-source flags are refused, the one-letter form with an
  # attached value included; other flags are appended after --config.
  log-agents-loki-logs-extra-args =
    let
      threads =
        (containerOf "loki-logs" (lokiLogsCluster {
          config.extraArgs = [
            "--threads"
            "2"
          ];
        })).args;
    in
    (
      lokiLogsRefuses [ "extraArgs sets \"--config-dir\", which this package does not accept" ] {
        extraArgs = [
          "--config-dir"
          "/x"
        ];
      }
      && lokiLogsRefuses [ "extraArgs sets \"-c=/x\", which this package does not accept" ] {
        extraArgs = [ "-c=/x" ];
      }
      && lokiLogsRefuses [ "extraArgs sets \"-c/x\", which this package does not accept" ] {
        extraArgs = [ "-c/x" ];
      }
      &&
        threads == [
          "--config"
          "/etc/vector/vector.yaml"
          "--threads"
          "2"
        ]
    )
    || throw "loki-logs extraArgs: ${
      builtins.toJSON {
        dir = lokiLogsRefusal {
          extraArgs = [
            "--config-dir"
            "/x"
          ];
        };
        inherit threads;
      }
    }";

  # The node name and the config-source variables are the package's; other
  # variables pass through.
  log-agents-loki-logs-env =
    let
      env =
        (containerOf "loki-logs" (lokiLogsCluster {
          config.env.VECTOR_LOG = "debug";
        })).env;
    in
    (
      lokiLogsRefuses [
        "env sets VECTOR_CONFIG_DIR, which comes from the package's settings, Vector's only config source. Put configuration in settings."
      ] { env.VECTOR_CONFIG_DIR = "/x"; }
      && lokiLogsRefuses [ "env sets VECTOR_SELF_NODE_NAME, which comes from the pod's node" ] {
        env.VECTOR_SELF_NODE_NAME = "x";
      }
      && builtins.any (e: e.name == "VECTOR_LOG" && e.value == "debug") env
    )
    || throw "loki-logs env: ${
      builtins.toJSON {
        configDir = lokiLogsRefusal { env.VECTOR_CONFIG_DIR = "/x"; };
        inherit env;
      }
    }";

  # A Loki with tenants on refuses a push without a tenant, so each agent
  # that is on must name one in its sink. A provider that does not say
  # whether tenants are on, such as an import with only serviceUrl, is
  # accepted either way, and the agents push to `out.pushUrl` when the
  # provider gives one. The contract checks the import's fields.
  log-agents-loki-logs-tenants =
    let
      lokiPkg = import ../../../packages/experimental/loki;
      tenantsOn = {
        loki = {
          package = lokiPkg;
          config.tenants.enabled = true;
        };
      };
      imported = out: {
        loki.package = eval.mkImport { inherit out; };
      };
      tenant = t: { sinks.loki.tenant_id = t; };
      endpointOf =
        extra:
        (vectorConfigOf "loki-logs" (lokiLogsCluster {
          inherit extra;
        })).sinks.loki.endpoint;
    in
    (
      evalFails (lokiLogsCluster {
        extra = tenantsOn;
      })
      && !evalFails (lokiLogsCluster {
        extra = tenantsOn;
        config.settings = tenant "team-a";
      })
      && evalFails (lokiLogsCluster {
        extra = tenantsOn;
        config = {
          settings = tenant "team-a";
          hostAuth.enabled = true;
        };
      })
      && !evalFails (lokiLogsCluster {
        extra = tenantsOn;
        config = {
          settings = tenant "team-a";
          hostAuth = {
            enabled = true;
            settings = tenant "hosts";
          };
        };
      })
      && !evalFails (lokiLogsCluster {
        config.settings = tenant "team-a";
      })
      &&
        endpointOf (imported {
          serviceUrl = "http://loki.example.net:3100";
        }) == "http://loki.example.net:3100"
      &&
        endpointOf (imported {
          serviceUrl = "http://loki.example.net:3100";
          pushUrl = "http://push.example.net:3100";
        }) == "http://push.example.net:3100"
      && evalFails (lokiLogsCluster {
        extra = imported {
          serviceUrl = "http://loki.example.net:3100";
          tenants.enabled = true;
        };
      })
      && evalFails (lokiLogsCluster {
        extra = imported {
          serviceUrl = "http://loki.example.net:3100";
          pushUrl = "loki.example.net:3100";
        };
      })
    )
    || throw "loki-logs tenants: ${
      builtins.toJSON (
        endpointOf (imported {
          serviceUrl = "http://loki.example.net:3100";
        })
      )
    }";

  # A loki dependency without out.serviceUrl has no push address.
  log-agents-loki-logs-loki-without-service-url =
    evalFails (lokiLogsCluster {
      loki = eval.mkImport { out.fqdn = "loki.example"; };
    })
    || throw "loki-logs takes a loki dependency without out.serviceUrl";

  # A priority-class dependency names the pods' class and adds the
  # PriorityClass to the DaemonSet's depends-on annotation.
  log-agents-loki-logs-priority-class =
    let
      ship = {
        package = import ../../../packages/stable/priority-class;
        config.value = 1000;
      };
      dependsOn =
        cluster:
        lib.filter (s: s != "") (
          lib.splitString "," (
            ((daemonSetOf "loki-logs" cluster).metadata.annotations or { }).${kixKeys.dependsOn} or ""
          )
        );
      unwired = lokiLogsCluster { extra.ship = ship; };
      wired = mkCluster [
        (
          { ref, ... }:
          {
            instances.logs = {
              loki.package = import ../../../packages/experimental/loki;
              storage = {
                package = pvcPackage;
                config = {
                  size = "1Gi";
                  storageClassName = "standard";
                };
              };
              standard-class = storageClassImport "standard";
              inherit ship;
              loki-logs = {
                package = lokiLogsPackage;
                approve = vectorApproval;
                deps.priorityClass = ref.logs.ship;
              };
            };
          }
        )
      ];
      added = lib.subtractLists (dependsOn unwired) (dependsOn wired);
    in
    (
      (daemonSetOf "loki-logs" wired).spec.template.spec.priorityClassName == "ship"
      && !((daemonSetOf "loki-logs" unwired).spec.template.spec ? priorityClassName)
      && builtins.length added == 1
    )
    || throw "loki-logs priorityClass: ${
      builtins.toJSON {
        unwired = dependsOn unwired;
        wired = dependsOn wired;
      }
    }";

  # The monitoring module refuses lokiLogs without its Loki. The message is
  # read from the module loaded through `caught`. With the real module the
  # build fails, and builds once lokiLogs is off too.
  log-agents-monitoring-loki-logs-without-loki =
    let
      # Grafana is off because its claim needs a StorageClass this cluster
      # does not have.
      monitoring = {
        enabled = true;
        grafana.enabled = false;
        loki.enabled = false;
        lokiLogs.enabled = true;
      };
      module = caught ../../../modules/experimental/monitoring.nix {
        inherit lib;
        kix = { };
        packages = { };
        ref = { };
        config.monitoring = monitoring // {
          namespace = "monitoring-system";
        };
      };
      message = module.config.content.instances.monitoring-system.loki-logs.content.deps.loki.thrown;
      packages = import ../../../packages { inherit lib; };
      withModule =
        monitoring:
        mkCluster [
          ../../../modules/experimental/monitoring.nix
          {
            _module.args.packages = packages;
            inherit monitoring;
            instances.monitoring-system = {
              node-exporter.approve = {
                hostNetwork = true;
                hostPID = true;
                hostPath = [ "/" ];
              };
            }
            // lib.optionalAttrs monitoring.lokiLogs.enabled { loki-logs.approve = vectorApproval; };
          }
        ];
    in
    (
      message
      == "monitoring.lokiLogs.enabled is true but monitoring.loki.enabled is false, so there is no Loki to ship to. Enable monitoring.loki, or turn lokiLogs off and declare a loki-logs instance with deps.loki pointing at your Loki."
      && evalFails (withModule monitoring)
      && !evalFails (withModule (monitoring // { lokiLogs.enabled = false; }))
    )
    || throw "monitoring lokiLogs without loki: ${builtins.toJSON message}";

  # hostAuth adds `<name>-host-auth` on every node: the journald source with
  # the journal matches passed to journalctl, an acknowledged sink, a
  # read-only mount of the journal directory, the -debian image from its own
  # image option, and a ServiceAccount with no token. The pod log agent is
  # the same with hostAuth on or off.
  log-agents-loki-logs-host-auth =
    let
      on = lokiLogsCluster { config.hostAuth.enabled = true; };
      off = lokiLogsCluster { };
      moved = lokiLogsCluster {
        config.hostAuth = {
          enabled = true;
          journalDirectory = "/run/log/journal";
          journalMatches = [ "_SYSTEMD_UNIT=ssh.service" ];
        };
      };
      ms = manifests on;
      settings = vectorConfigOf "loki-logs-host-auth" on;
      ds = daemonSetOf "loki-logs-host-auth" on;
      podSpec = ds.spec.template.spec;
      container = builtins.head podSpec.containers;
      journalVolume = lib.findFirst (v: v.name == "host-logs") null podSpec.volumes;
      journalMount = lib.findFirst (m: m.name == "host-logs") null container.volumeMounts;
      movedDs = daemonSetOf "loki-logs-host-auth" moved;
      movedSettings = vectorConfigOf "loki-logs-host-auth" moved;
      sa = byName "loki-logs-host-auth" (ofKind "ServiceAccount" ms);
      image =
        (lokiLogsPackage {
          inherit lib scope;
          kix = kixlib;
        }).options.hostAuth.image.default;
      scope = {
        instanceName = "loki-logs";
        namespaceName = "logs";
      };
      offMs = manifests off;
    in
    (
      settings.sources.host_auth.type == "journald"
      && settings.sources.host_auth.journal_directory == "/var/log/journal"
      &&
        settings.sources.host_auth.extra_args == [
          "SYSLOG_FACILITY=4"
          "SYSLOG_FACILITY=10"
        ]
      && !(settings.sources.host_auth ? include_matches)
      && !(settings.sources ? kubernetes_logs)
      && settings.transforms.host_auth_recent.inputs == [ "host_auth" ]
      && settings.sinks.loki.inputs == [ "host_auth_recent" ]
      && settings.sinks.loki.endpoint == on.instances.logs.loki.out.serviceUrl
      &&
        settings.sinks.loki.labels == {
          job = "host-auth";
          node = "{{ node }}";
        }
      && settings.sinks.loki.remove_label_fields
      && settings.sinks.loki.acknowledgements.enabled
      &&
        journalVolume.hostPath == {
          path = "/var/log/journal";
          type = "Directory";
        }
      && journalMount.mountPath == "/var/log/journal"
      && journalMount.readOnly
      && !(builtins.any (v: v.name == "var-log") podSpec.volumes)
      && container.image == "${image.repository}:${image.tag}@${image.digest}"
      && lib.hasSuffix "-debian" image.tag
      && podSpec.serviceAccountName == "loki-logs-host-auth"
      && sa.automountServiceAccountToken == false
      && podSpec.tolerations == [ { operator = "Exists"; } ]
      && ds.spec.selector.matchLabels."app.kubernetes.io/name" == "loki-logs-host-auth"
      &&
        (lib.findFirst (v: v.name == "host-logs") null movedDs.spec.template.spec.volumes).hostPath.path
        == "/run/log/journal"
      && movedSettings.sources.host_auth.journal_directory == "/run/log/journal"
      && movedSettings.sources.host_auth.extra_args == [ "_SYSTEMD_UNIT=ssh.service" ]
      # The pod log agent does not change.
      && daemonSetOf "loki-logs" on == daemonSetOf "loki-logs" off
      && vectorConfigOf "loki-logs" on == vectorConfigOf "loki-logs" off
      && daemonSetOf "loki-logs-host-auth" off == null
      && byName "loki-logs-host-auth-config" (ofKind "ConfigMap" offMs) == null
      &&
        builtins.all
          (
            m:
            evalFails (lokiLogsCluster {
              config.hostAuth = {
                enabled = true;
                journalMatches = m;
              };
            })
          )
          [
            [ "--since=yesterday" ]
            [
              "+"
              "SYSLOG_FACILITY=4"
            ]
            [
              "SYSLOG_FACILITY=4"
              "+"
            ]
          ]
      && !evalFails (lokiLogsCluster {
        config.hostAuth = {
          enabled = true;
          journalMatches = [
            "SYSLOG_FACILITY=4"
            "+"
            "_COMM=sshd"
          ];
        };
      })
    )
    || throw "loki-logs hostAuth: ${
      builtins.toJSON {
        inherit settings journalVolume journalMount;
        image = container.image;
      }
    }";

  # The host-auth agent locks its source's type, journal directory, and
  # journalctl arguments, and its sink's type and endpoint; the rest stays
  # open.
  log-agents-loki-logs-host-auth-locked-settings =
    let
      hostAuth = settings: {
        hostAuth = {
          enabled = true;
          inherit settings;
        };
      };
      accepted = vectorConfigOf "loki-logs-host-auth" (lokiLogsCluster {
        config = hostAuth {
          sources.host_auth.batch_size = 32;
          sinks.loki.tenant_id = "a";
        };
      });
      locked = what: "hostAuth.settings overrides ${what}, which this package sets itself.";
    in
    (
      lokiLogsRefuses
        [
          (locked "sources.host_auth.journal_directory")
          "To change sources.host_auth.journal_directory, set hostAuth.journalDirectory instead."
        ]
        (hostAuth {
          sources.host_auth.journal_directory = "/x";
        })
      &&
        lokiLogsRefuses
          [
            (locked "sources.host_auth.extra_args")
            "To change sources.host_auth.extra_args, set hostAuth.journalMatches instead."
          ]
          (hostAuth {
            sources.host_auth.extra_args = [ ];
          })
      && lokiLogsRefuses [ (locked "sinks.loki.endpoint") ] (hostAuth {
        sinks.loki.endpoint = "http://x:1";
      })
      && lokiLogsRefuses [ (locked "sources.host_auth.type") ] (hostAuth {
        sources.host_auth.type = "file";
      })
      && accepted.sources.host_auth.batch_size == 32
      && accepted.sinks.loki.tenant_id == "a"
    )
    || throw "loki-logs hostAuth locked settings: ${
      builtins.toJSON {
        dir = lokiLogsRefusal (hostAuth {
          sources.host_auth.journal_directory = "/x";
        });
        inherit accepted;
      }
    }";

  # apiServerAudit adds `<name>-audit` on control-plane nodes. It reads the
  # audit log and the files kube-apiserver rotates it to, and mounts only
  # their directory, with its own ServiceAccount, config, selector, and
  # metrics Service. Off, none of it renders.
  log-agents-loki-logs-api-server-audit =
    let
      path = "/var/lib/rancher/rke2/server/logs/audit.log";
      on = lokiLogsCluster {
        config.apiServerAudit = {
          enabled = true;
          inherit path;
        };
      };
      includeOf =
        p:
        (vectorConfigOf "loki-logs-audit" (lokiLogsCluster {
          config.apiServerAudit = {
            enabled = true;
            path = p;
          };
        })).sources.api_server_audit.include;
      ms = manifests on;
      settings = vectorConfigOf "loki-logs-audit" on;
      ds = daemonSetOf "loki-logs-audit" on;
      podSpec = ds.spec.template.spec;
      container = builtins.head podSpec.containers;
      sa = byName "loki-logs-audit" (ofKind "ServiceAccount" ms);
      services = ofKind "Service" ms;
      auditService = byName "loki-logs-audit-metrics" services;
      mainService = byName "loki-logs-metrics" services;
      volumeNames = map (v: v.name) podSpec.volumes;
      logVolume = lib.findFirst (v: v.name == "host-logs") null podSpec.volumes;
      logMount = lib.findFirst (m: m.name == "host-logs") null container.volumeMounts;
      dataVolume = lib.findFirst (v: v.name == "data") null podSpec.volumes;
      offMs = manifests (lokiLogsCluster { });
    in
    (
      settings.sources.api_server_audit.include == [
        path
        "/var/lib/rancher/rke2/server/logs/audit-*.log"
      ]
      &&
        includeOf "/var/log/audit/kube.audit.json" == [
          "/var/log/audit/kube.audit.json"
          "/var/log/audit/kube.audit-*.json"
        ]
      &&
        includeOf "/var/log/audit/audit" == [
          "/var/log/audit/audit"
          "/var/log/audit/audit-*"
        ]
      && settings.transforms.api_server_audit_time.inputs == [ "api_server_audit" ]
      && settings.sinks.loki.inputs == [ "api_server_audit_time" ]
      && settings.sources.api_server_audit.oldest_first
      && settings.sources.api_server_audit.max_line_bytes == 262144
      && settings.sinks.loki.encoding.codec == "text"
      && settings.sinks.loki.acknowledgements.enabled
      &&
        settings.sinks.loki.labels == {
          job = "k8s-audit";
          node = "{{ node }}";
        }
      && !(settings.sources ? kubernetes_logs)
      && ds.spec.selector.matchLabels."app.kubernetes.io/name" == "loki-logs-audit"
      && (daemonSetOf "loki-logs" on).spec.selector.matchLabels."app.kubernetes.io/name" == "loki-logs"
      && podSpec.serviceAccountName == "loki-logs-audit"
      && sa.automountServiceAccountToken == false
      && podSpec.tolerations == [ { operator = "Exists"; } ]
      &&
        (builtins.head podSpec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms)
        .matchExpressions == [
          {
            key = "node-role.kubernetes.io/control-plane";
            operator = "Exists";
          }
        ]
      && lib.hasSuffix "-distroless-libc" (lib.head (lib.splitString "@" container.image))
      && !(builtins.elem "var-log" volumeNames)
      &&
        logVolume.hostPath == {
          path = "/var/lib/rancher/rke2/server/logs";
          type = "Directory";
        }
      && logMount.readOnly
      && dataVolume.hostPath.path == "/var/lib/vector/logs.loki-logs-audit"
      && auditService.metadata.labels."app.kubernetes.io/name" == "loki-logs-audit"
      && mainService.metadata.labels."app.kubernetes.io/name" == "loki-logs"
      && byName "loki-logs-audit" (ofKind "DaemonSet" offMs) == null
      && byName "loki-logs-audit-config" (ofKind "ConfigMap" offMs) == null
      && byName "loki-logs-audit" (ofKind "ServiceAccount" offMs) == null
    )
    || throw "loki-logs apiServerAudit: ${
      builtins.toJSON {
        inherit settings podSpec;
        saSpec = sa;
      }
    }";

  # The health Job checks the host agents too, through VECTOR_QUIET_AGENTS,
  # only for the host agents that are on, and runs again when the pod log
  # DaemonSet or one of theirs changes. Without them its env is the pod log
  # agents' alone. clickhouse-logs' Job runs again when its DaemonSet
  # changes too.
  log-agents-loki-logs-health-host-agents =
    let
      jobOf =
        config:
        byName "loki-logs-health" (
          ofKind "Job" (
            manifests (lokiLogsCluster {
              config = config // {
                healthCheck.enabled = true;
              };
            })
          )
        );
      checksumsOf =
        config:
        builtins.filter (lib.hasPrefix "checksum/daemonset") (
          builtins.attrNames (jobOf config).spec.template.metadata.annotations
        );
      envOf =
        config:
        let
          job = byName "loki-logs-health" (
            ofKind "Job" (
              manifests (lokiLogsCluster {
                config = config // {
                  healthCheck.enabled = true;
                };
              })
            )
          );
        in
        builtins.listToAttrs (
          map (
            e: lib.nameValuePair e.name (e.value or null)
          ) (builtins.head job.spec.template.spec.containers).env
        );
      path = "/var/log/kubernetes/audit/audit.log";
      urlOf = service: "http://${service}.logs.svc.cluster.local:9598/metrics";
      none = envOf { };
      hostAuthOnly = envOf { hostAuth.enabled = true; };
      both = envOf {
        hostAuth.enabled = true;
        apiServerAudit = {
          enabled = true;
          inherit path;
        };
      };
    in
    (
      !(none ? VECTOR_QUIET_AGENTS)
      && none.VECTOR_SINK == "loki"
      && hostAuthOnly.VECTOR_QUIET_AGENTS == "loki@${urlOf "loki-logs-host-auth-metrics"}"
      &&
        both.VECTOR_QUIET_AGENTS
        == "loki@${urlOf "loki-logs-host-auth-metrics"} loki@${urlOf "loki-logs-audit-metrics"}"
      && both.VECTOR_METRICS_URL == none.VECTOR_METRICS_URL
      && checksumsOf { } == [ "checksum/daemonset-loki-logs" ]
      &&
        checksumsOf {
          hostAuth.enabled = true;
          apiServerAudit = {
            enabled = true;
            inherit path;
          };
        } == [
          "checksum/daemonset-loki-logs"
          "checksum/daemonset-loki-logs-audit"
          "checksum/daemonset-loki-logs-host-auth"
        ]
      &&
        builtins.filter (lib.hasPrefix "checksum/daemonset") (
          builtins.attrNames
            (byName "clickhouse-logs-health" (
              ofKind "Job" (
                manifests (clickhouseLogsCluster {
                  config.healthCheck.enabled = true;
                })
              )
            )).spec.template.metadata.annotations
        ) == [ "checksum/daemonset-clickhouse-logs" ]
    )
    || throw "loki-logs health host agents: ${builtins.toJSON { inherit none hostAuthOnly both; }}";

  # With a prometheus, each agent set gets its own ServiceMonitor, and each
  # selects only its own metrics Service. The host agents get alert rules.
  log-agents-loki-logs-service-monitors =
    let
      ms = manifests (lokiLogsCluster {
        extra.prometheus.package = prometheusStub;
        config = {
          hostAuth.enabled = true;
          apiServerAudit = {
            enabled = true;
            path = "/var/log/kubernetes/audit/audit.log";
          };
        };
      });
      monitors = ofKind "ServiceMonitor" ms;
      services = ofKind "Service" ms;
      selects =
        monitor: service:
        lib.all (k: (service.metadata.labels.${k} or null) == monitor.spec.selector.matchLabels.${k}) (
          builtins.attrNames monitor.spec.selector.matchLabels
        );
      selected = n: map (s: s.metadata.name) (builtins.filter (selects (byName n monitors)) services);
      alertsOf =
        n:
        map (r: r.alert)
          (builtins.head (byName "${n}-alerts" (ofKind "PrometheusRule" ms)).spec.groups).rules;
    in
    (
      selected "loki-logs" == [ "loki-logs-metrics" ]
      && selected "loki-logs-host-auth" == [ "loki-logs-host-auth-metrics" ]
      && selected "loki-logs-audit" == [ "loki-logs-audit-metrics" ]
      &&
        alertsOf "loki-logs-host-auth" == [
          "LokiLogsHostAuthDiscarded"
          "LokiLogsHostAuthErrors"
        ]
      &&
        alertsOf "loki-logs-audit" == [
          "LokiLogsAuditDiscarded"
          "LokiLogsAuditErrors"
          "LokiLogsAuditSilent"
        ]
    )
    || throw "loki-logs ServiceMonitors: ${
      builtins.toJSON {
        names = map (m: m.metadata.name) monitors;
        main = selected "loki-logs";
      }
    }";

  # apiServerAudit needs a path, a control plane the cluster runs itself,
  # and a path with no `.`, `..`, or empty parts in a directory named log,
  # logs, or audit, or under /var/log. Its settings lock the source's
  # files and read order, and the refusal names the option to use instead. The scope.fail
  # refusals are checked with evalFails only, because the build also reads
  # the refused path as a string, so the rendering package cannot show
  # their messages.
  log-agents-loki-logs-api-server-audit-refusals =
    let
      audit = attrs: {
        apiServerAudit = {
          enabled = true;
        }
        // attrs;
      };
      path = "/var/log/kubernetes/audit/audit.log";
      managed = {
        cluster.capabilities.managedControlPlane = true;
      };
    in
    (
      evalFails (lokiLogsCluster {
        config = audit { };
      })
      && evalFails (lokiLogsCluster {
        cluster = managed;
        config = audit { inherit path; };
      })
      && !evalFails (lokiLogsCluster {
        cluster = managed;
      })
      && evalFails (lokiLogsCluster {
        config = audit { path = "/audit.log"; };
      })
      && evalFails (lokiLogsCluster {
        config = audit { path = "audit/audit.log"; };
      })
      &&
        builtins.all
          (
            p:
            evalFails (lokiLogsCluster {
              config = audit { path = p; };
            })
          )
          [
            "/etc/kubernetes/audit.log"
            "/etc/audit.log"
            "/var/lib/rancher/rke2/server/audit.log"
            "/etc/rancher/rke2/audit.log"
            "/etc/kubernetes/pki/audit.log"
            "/etc/./audit.log"
            "/etc//audit.log"
            "/var/log/../../etc/kubernetes/pki/audit.log"
            "/etc/kubernetes/audit/../pki/audit.log"
          ]
      &&
        builtins.all
          (
            p:
            !evalFails (lokiLogsCluster {
              config = audit { path = p; };
            })
          )
          [
            "/etc/kubernetes/audit/audit.log"
            "/var/lib/rancher/rke2/server/logs/audit.log"
            "/var/lib/rancher/k3s/server/logs/audit.log"
            "/var/log/audit.log"
          ]
      && !evalFails (lokiLogsCluster {
        config = audit { inherit path; };
      })
      &&
        lokiLogsRefuses
          [
            "apiServerAudit.settings overrides sources.api_server_audit.include, which this package sets itself."
          ]
          (audit {
            inherit path;
            settings.sources.api_server_audit.include = [ "/x" ];
          })
      &&
        lokiLogsRefuses [ "To change sources.api_server_audit.include, set apiServerAudit.path instead." ]
          (audit {
            inherit path;
            settings.sources.api_server_audit.include = [ "/x" ];
          })
      &&
        lokiLogsRefuses [ "apiServerAudit.settings overrides sources.api_server_audit.oldest_first" ]
          (audit {
            inherit path;
            settings.sources.api_server_audit.oldest_first = false;
          })
      &&
        lokiLogsRefuses
          [ "apiServerAudit.settings overrides sinks.loki.endpoint, which this package sets itself." ]
          (audit {
            inherit path;
            settings.sinks.loki.endpoint = "http://x:1";
          })
      &&
        (vectorConfigOf "loki-logs-audit" (lokiLogsCluster {
          config = audit {
            inherit path;
            settings.sinks.loki.tenant_id = "a";
          };
        })).sinks.loki.tenant_id == "a"
    )
    || throw "loki-logs apiServerAudit refusals: ${
      builtins.toJSON {
        includeRefusal = lokiLogsRefusal (audit {
          inherit path;
          settings.sources.api_server_audit.include = [ "/x" ];
        });
      }
    }";

  # clickhouse-logs' own locked paths, on top of the shared ones; its batch
  # settings stay open.
  log-agents-clickhouse-logs-locked-settings =
    let
      who = "settings overrides ";
      accepted = vectorConfigOf "clickhouse-logs" (clickhouseLogsCluster {
        config.settings.sinks.clickhouse.batch.timeout_secs = 7;
      });
    in
    (
      clickhouseLogsRefuses [ "${who}sinks.clickhouse.endpoint," ] {
        settings.sinks.clickhouse.endpoint = "http://x:1";
      }
      && clickhouseLogsRefuses [ "${who}sinks.clickhouse.table," ] {
        settings.sinks.clickhouse.table = "t";
      }
      && clickhouseLogsRefuses [ "${who}sinks.clickhouse.auth," ] {
        settings.sinks.clickhouse.auth.password = "p";
      }
      && clickhouseLogsRefuses [ "${who}sinks.clickhouse.database," ] {
        settings.sinks.clickhouse.database = "d";
      }
      && clickhouseLogsRefuses [ "${who}secret.credentials," ] {
        settings.secret.credentials.path = "/x";
      }
      && clickhouseLogsRefuses [ "${who}sinks.metrics.address," ] {
        settings.sinks.metrics.address = "0.0.0.0:1";
      }
      && accepted.sinks.clickhouse.batch.timeout_secs == 7
    )
    || throw "clickhouse-logs locked settings: ${builtins.toJSON accepted.sinks.clickhouse}";

  # The clickhouseDatabase check names the privileges the resolved user has
  # and the one to add; the lib prefixes the instance.
  log-agents-clickhouse-logs-insert-privilege =
    let
      package = clickhouseLogsPackage {
        inherit lib;
        scope = {
          instanceName = "clickhouse-logs";
          namespaceName = "chlogs";
        };
        kix = kixlib;
      };
      messagesFor =
        privileges:
        map (a: a.message) (package.deps.clickhouseDatabase.assertions { out = { inherit privileges; }; });
    in
    (
      messagesFor [ "INSERT" ] == [ ]
      && messagesFor [ "ALL" ] == [ ]
      &&
        messagesFor [ "SELECT" ] == [
          "deps.clickhouseDatabase resolved to a clickhouse-database instance whose user has only SELECT, and the agent inserts rows. Add \"INSERT\" to that instance's privileges."
        ]
      &&
        messagesFor [ ] == [
          "deps.clickhouseDatabase resolved to a clickhouse-database instance whose user has no privileges, and the agent inserts rows. Add \"INSERT\" to that instance's privileges."
        ]
    )
    || throw "clickhouse-logs privileges: ${builtins.toJSON (messagesFor [ "SELECT" ])}";

  # A one-letter owned flag also refuses its attached-value form; a long
  # flag that starts with the same letter, and the other letter case, pass.
  log-agents-merge-args-short-flags =
    let
      args = [
        {
          names = [ "-c" ];
          reason = "the package renders the config.";
        }
      ];
      guard = compose.mergeArgs {
        scope.fail = (caught ../../core/error.nix { inherit lib; }).fail;
        parser = "gnu";
        inherit args;
      };
      passes =
        extraArgs:
        kixlib.mergeArgs {
          scope.fail = kixlib.fail;
          parser = "gnu";
          inherit args;
        } extraArgs == extraArgs;
    in
    (
      lib.hasPrefix
        "extraArgs sets \"-c/etc/x\", which this package does not accept: the package renders the config."
        (guard [ "-c/etc/x" ]).thrown
      && builtins.isAttrs (guard [ "-c" ])
      && builtins.isAttrs (guard [ "-c=/x" ])
      && passes [ "--cache" ]
      && passes [ "-C/x" ]
      && passes [ "-v" ]
    )
    || throw "mergeArgs short flags: ${builtins.toJSON (guard [ "-c/etc/x" ])}";
}
