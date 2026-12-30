# Tests for the valkey package and the kix/lib behaviour it relies on: an
# import of a package whose `build` is a list, resolution errors that name
# the instance asking for the dependency, the package's checks on its
# config maps and options, and the rendered valkey.conf.

{
  lib,
  eval,
  kixlib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  dataVersionsOf,
  evalFails,
  netpolOn,
  prometheusStub,
  ...
}:

let
  valkeyPackage = import ../../../packages/stable/valkey;
  secretPackage = import ../../../packages/stable/secret;
  conf = import ../../../packages/stable/valkey/conf.nix {
    inherit lib;
    kix = kixlib;
  };

  # The package's top-level attributes. `options` and `assertions` read no
  # instance scope.
  valkeyAttrs = valkeyPackage {
    scope = {
      instanceName = "valkey";
      namespaceName = "cache";
    };
    inherit lib;
    kix = kixlib;
    availability = "none";
  };

  # A cluster with valkey in `cache` and a secret aliased valkeyPassword
  # that holds `secretData`.
  valkeyCluster =
    {
      config ? { },
      secretData ? {
        password = "pw";
      },
      extra ? { },
    }:
    mkCluster [
      extra
      {
        instances.cache = {
          valkey-password = {
            package = secretPackage;
            aliases = [ "valkeyPassword" ];
            config.stringData = secretData;
          };
          valkey = {
            package = valkeyPackage;
            inherit config;
          };
        };
      }
    ];

  valkeyConfOf =
    cluster: (byName "valkey-files" (ofKind "ConfigMap" (manifests cluster))).data."valkey.conf";

  # A package shaped like valkey: a main build entry with a Deployment and
  # its Service, and a kix.monitor entry.
  listBuildPackage =
    { scope, kix, ... }:
    {
      meta.version = "test";
      options.metrics = kix.options.monitor;
      build = [
        (
          { self, scope, ... }:
          {
            deployment = scope.mkDeployment {
              name = "cache";
              spec = {
                replicas = 1;
                selector.matchLabels = scope.selectorLabels;
                template = {
                  metadata.labels = scope.selectorLabels;
                  spec.containers = [
                    {
                      name = "cache";
                      image = "cache:1";
                      ports = [
                        {
                          name = "tcp";
                          containerPort = 6379;
                        }
                      ];
                    }
                  ];
                };
              };
            };
            service = self.deployment |> kix.service.fromWorkload { name = "cache"; } |> scope.mkResource;
            root = self.service;
          }
        )
        (kix.monitor { service = "service"; })
      ];
    };

  # Writes the address of its `cache` dependency into a ConfigMap.
  cacheConsumer = {
    meta.version = "test";
    build =
      {
        self,
        scope,
        cache,
        ...
      }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "cache-consumer";
          extra.data = {
            host = cache.out.fqdn;
            port = cache.out.port;
          };
        };
        root = self.cm;
      };
  };

  # Requires `secretValue`, which nothing in the cluster provides.
  secretConsumer = {
    meta = {
      version = "test";
      defaultAliases = [ "cache" ];
    };
    build =
      {
        self,
        scope,
        secretValue,
        ...
      }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "secret-consumer";
        };
        root = self.cm;
      };
  };
in
{
  # `kix.mkImport { from = listBuildPackage; }` runs both build entries; a
  # consumer reads the imported Service's fqdn and port.
  valkey-import-list-build =
    let
      cluster = mkCluster [
        {
          instances.cache.cache.package = eval.mkImport { from = listBuildPackage; };
          instances.app.consumer.package = cacheConsumer;
        }
      ];
      cm = byName "cache-consumer" (ofKind "ConfigMap" (manifests cluster));
      data = if cm == null then { } else cm.data;
    in
    (data.host or null == "cache.cache.svc.cluster.local" && data.port or null == "6379")
    || throw "import of a list build: consumer data ${builtins.toJSON data}";

  # A missing dependency fails the build for a declared requester and for
  # one that auto-instantiation added. tryEval drops the message, so
  # lib-eval-messages checks its text through resolveArg.
  valkey-missing-dep-fails-declared-and-added =
    let
      direct = mkCluster [ { instances.app.cache.package = secretConsumer; } ];
      auto = mkCluster [
        {
          availablePackages.cache.package = secretConsumer;
          instances.app.consumer.package = cacheConsumer;
        }
      ];
    in
    (evalFails direct && evalFails auto) || throw "a missing dependency evaluated";

  # Each refused directive gets one error that names the option and the
  # directive's path; an ordinary directive passes.
  valkey-reserved-directives =
    let
      settingsOf = conf.refusals "settings" (conf.reservedSettings 6379);
      primaryOf = conf.refusals "sentinel.primarySettings" conf.reservedPrimarySettings;
      got = {
        port = settingsOf { port = 1; };
        PORT = settingsOf { PORT = 1; };
        bind = settingsOf { bind = "127.0.0.1"; };
        masteruser = settingsOf { masteruser = "x"; };
        rename = settingsOf { rename-command = "PING \"\""; };
        upper = settingsOf { Appendonly = "no"; };
        notName = settingsOf { "appendonly yes\nport" = "7000"; };
        monitor = primaryOf { monitor = "x"; };
        primaryRename = primaryOf { rename-command = "x"; };
        primaryScript = primaryOf { client-reconfig-script = "/x"; };
        ordinary = settingsOf {
          maxmemory-policy = "allkeys-lru";
          save = [ "900 1" ];
        };
      };
      says =
        phrase: errors: builtins.length errors == 1 && lib.hasInfix phrase (builtins.head errors).message;
    in
    (
      says "settings.port cannot be set here because the Services and probes use port 6379." got.port
      && (builtins.head got.port).fix == "Remove `port` from `settings`."
      && (builtins.head got.port).option == "settings"
      && (builtins.head got.monitor).option == "sentinel.primarySettings"
      && says "settings.PORT cannot be set here" got.PORT
      && says "settings.bind cannot be set here" got.bind
      && says "settings.masteruser cannot be set here because replicas authenticate" got.masteruser
      && says "settings.rename-command cannot be set here" got.rename
      && says "settings.Appendonly must be lowercase" got.upper
      && (builtins.head got.upper).fix == "Rename `Appendonly` to `appendonly` in `settings`."
      && says ''settings."appendonly yes\nport" is not a valid Valkey directive name'' got.notName
      && says "sentinel.primarySettings.monitor cannot be set here" got.monitor
      && says "sentinel.primarySettings.rename-command cannot be set here" got.primaryRename
      && says "sentinel.primarySettings.client-reconfig-script cannot be set here" got.primaryScript
      && (builtins.head got.primaryScript).id == "K0481"
      && got.ordinary == [ ]
    )
    || throw "valkey refusals: ${builtins.toJSON got}";

  # A string value with a line break would write a second directive, so
  # the option types refuse it in both maps.
  valkey-settings-line-breaks =
    let
      valueOf =
        option: def:
        (lib.evalModules {
          modules = [
            { options.v = option; }
            { v = def; }
          ];
        }).config.v;
      accepts = option: def: (builtins.tryEval (builtins.deepSeq (valueOf option def) true)).success;
      settings = valkeyAttrs.options.settings;
      primarySettings = valkeyAttrs.options.sentinel.primarySettings;
      results = {
        plain = accepts settings { appendonly = "yes"; };
        list = accepts settings { save = [ "900 1" ]; };
        newline = accepts settings { appendonly = "yes\nport 7000"; };
        listNewline = accepts settings { save = [ "900 1\nport 7000" ]; };
        carriageReturn = accepts settings { appendonly = "yes\rport 7000"; };
        primaryNewline = accepts primarySettings { failover-timeout = "1\nmonitor x"; };
        primaryInt = accepts primarySettings { failover-timeout = 20000; };
      };
    in
    results == {
      plain = true;
      list = true;
      newline = false;
      listNewline = false;
      carriageReturn = false;
      primaryNewline = false;
      primaryInt = true;
    }
    || throw "valkey line breaks: ${builtins.toJSON results}";

  # A Sentinel pod saves the current primary on its data volume, and is Ready
  # only when the other Sentinels see it in sync. The pods start together,
  # because each waits for the others. A standalone pod has none of this.
  valkey-sentinel-state-and-readiness =
    let
      shape =
        enabled:
        let
          objects = manifests (valkeyCluster {
            config.sentinel = { inherit enabled; };
          });
          inherit (byName "valkey" (ofKind "StatefulSet" objects)) spec;
          inherit (spec.template.spec) containers;
          sentinel = lib.findFirst (c: c.name == "sentinel") null containers;
          files = (byName "valkey-files" (ofKind "ConfigMap" objects)).data;
        in
        {
          start = spec.podManagementPolicy;
          remembers = files ? "remember.sh";
          setsScript = lib.hasInfix "sentinel client-reconfig-script primary /opt/valkey/remember.sh\n" (
            files."sentinel.conf" or ""
          );
          dataMount =
            sentinel != null
            && builtins.any (m: m.name == "data" && m.mountPath == "/data") sentinel.volumeMounts;
          ready = if sentinel == null then null else sentinel.readinessProbe.exec.command;
          timeout = if sentinel == null then null else sentinel.readinessProbe.timeoutSeconds;
        };
      got = map shape [
        true
        false
      ];
    in
    got == [
      {
        start = "Parallel";
        remembers = true;
        setsScript = true;
        dataMount = true;
        ready = [
          "/opt/valkey/probe.sh"
          "joined"
        ];
        timeout = 10;
      }
      {
        start = "OrderedReady";
        remembers = false;
        setsScript = false;
        dataMount = false;
        ready = null;
        timeout = null;
      }
    ]
    || throw "valkey sentinel state: ${builtins.toJSON got}";

  # With Sentinel, the valkey and sentinel containers find the other pods in an
  # /etc/hosts of their own, which an init container creates. One standalone pod
  # has none of it.
  valkey-sentinel-hosts-file =
    let
      shape =
        enabled:
        let
          pod =
            (byName "valkey" (
              ofKind "StatefulSet" (
                manifests (valkeyCluster {
                  config.sentinel = { inherit enabled; };
                })
              )
            )).spec.template.spec;
          hostsMounts = map (c: {
            inherit (c) name;
            mounts = builtins.filter (m: m.name == "hosts") c.volumeMounts;
          }) (builtins.filter (c: c ? volumeMounts) ((pod.initContainers or [ ]) ++ pod.containers));
        in
        {
          volumes = builtins.filter (v: v.name == "hosts") pod.volumes;
          mounts = builtins.filter (c: c.mounts != [ ]) hostsMounts;
        };
      etcHosts = {
        name = "hosts";
        mountPath = "/etc/hosts";
        subPath = "hosts";
      };
      got = map shape [
        true
        false
      ];
    in
    got == [
      {
        volumes = [
          {
            name = "hosts";
            emptyDir.sizeLimit = "1Mi";
          }
        ];
        mounts = [
          {
            name = "hosts";
            mounts = [
              {
                name = "hosts";
                mountPath = "/hosts";
              }
            ];
          }
          {
            name = "valkey";
            mounts = [ (etcHosts // { readOnly = true; }) ];
          }
          {
            name = "sentinel";
            mounts = [ etcHosts ];
          }
        ];
      }
      {
        volumes = [ ];
        mounts = [ ];
      }
    ]
    || throw "valkey hosts file: ${builtins.toJSON got}";

  # A running pod keeps the scripts and probes it started with. Kubernetes
  # updates the files of a mounted ConfigMap in running pods too, so only the
  # init container that copies them may mount it.
  valkey-pods-keep-their-files =
    let
      readers =
        enabled:
        let
          pod =
            (byName "valkey" (
              ofKind "StatefulSet" (
                manifests (valkeyCluster {
                  config.sentinel = { inherit enabled; };
                })
              )
            )).spec.template.spec;
          mounting =
            volume:
            map (c: c.name) (
              builtins.filter (c: lib.any (m: m.name == volume) (c.volumeMounts or [ ])) (
                pod.initContainers ++ pod.containers
              )
            );
        in
        {
          configMaps = map (v: v.name) (builtins.filter (v: v ? configMap) pod.volumes);
          config = mounting "config";
          files = mounting "files";
        };
      got = map readers [
        true
        false
      ];
    in
    got == [
      {
        configMaps = [ "config" ];
        config = [ "files" ];
        files = [
          "files"
          "hosts"
          "valkey"
          "sentinel"
        ];
      }
      {
        configMaps = [ "config" ];
        config = [ "files" ];
        files = [
          "files"
          "valkey"
        ];
      }
    ]
    || throw "valkey files: ${builtins.toJSON got}";

  # A consumer in another namespace is wired only by a `ref`. The network rules
  # cover both directions, and reading Valkey's own secret from there fails.
  valkey-serves-other-namespaces =
    let
      consumer =
        ownPassword:
        { scope, ... }:
        {
          meta = {
            description = "Reads a Valkey";
            owner = "app-team";
          };
          build =
            {
              self,
              redis,
              valkeyPassword,
              ...
            }:
            {
              root = self.app;
              app = scope.mkDeployment {
                name = "app";
                spec = {
                  replicas = 1;
                  selector.matchLabels.app = "app";
                  template.spec.containers = [
                    {
                      name = "app";
                      image = "example.com/app:1";
                      env = kixlib.mkEnvVars {
                        HOST = redis.out.host;
                        SENTINEL_PORT = redis.out.sentinel.port;
                        PASSWORD = (if ownPassword then valkeyPassword else redis.out.credentials).out.keyRef "password";
                      };
                      resources.limits.memory = "64Mi";
                    }
                  ];
                };
              };
            };
        };
      secretFor = {
        package = secretPackage;
        aliases = [ "valkeyPassword" ];
        config.stringData.password = "pw";
      };
      cluster =
        {
          ownPassword ? true,
          named ? true,
        }:
        mkCluster [
          netpolOn
          (
            { ref, ... }:
            {
              instances.cache = {
                valkey-password = secretFor;
                valkey = {
                  package = valkeyPackage;
                  config.sentinel.enabled = true;
                };
              };
              instances.shop = {
                valkey-password = secretFor;
                app = {
                  package = consumer ownPassword;
                  deps = lib.optionalAttrs named { redis = ref.cache.valkey; };
                };
              };
            }
          )
        ];
      policies = ofKind "CiliumNetworkPolicy" (manifests (cluster { }));
      # Return the ports of the rules of `kind` with `attrs` in `namespace`.
      portsOf =
        namespace: kind: attrs:
        lib.concatMap (r: map (p: toString p.port) r.ports) (
          builtins.filter (r: r.stubRule or null == kind && lib.matchAttrs attrs r) (
            lib.concatMap (p: (p.spec.egress or [ ]) ++ (p.spec.ingress or [ ])) (
              builtins.filter (p: p.metadata.namespace == namespace) policies
            )
          )
        );
      hasBoth =
        ports:
        lib.subtractLists ports [
          "6379"
          "26379"
        ] == [ ];
      got = {
        clientMayCall = hasBoth (portsOf "shop" "service-egress" { namespace = "cache"; });
        valkeyMayBeCalled = hasBoth (portsOf "cache" "caller-ingress" { callerNamespace = "shop"; });
        unnamedFails = evalFails (cluster {
          named = false;
        });
        foreignSecretFails = evalFails (cluster {
          ownPassword = false;
        });
      };
    in
    builtins.all lib.id (builtins.attrValues got)
    || throw "valkey in another namespace: ${builtins.toJSON got}";

  # Only a secret that declares `second-password` gives the pods a second one.
  valkey-second-password =
    let
      secondOf =
        secretData:
        map
          (
            c:
            (lib.findFirst (e: e.name == "SECOND_PASSWORD") { valueFrom.secretKeyRef.key = null; } c.env)
            .valueFrom.secretKeyRef.key
          )
          (
            builtins.filter
              (
                c:
                builtins.elem c.name [
                  "valkey"
                  "sentinel"
                ]
              )
              (byName "valkey" (
                ofKind "StatefulSet" (
                  manifests (valkeyCluster {
                    inherit secretData;
                    config.sentinel.enabled = true;
                  })
                )
              )).spec.template.spec.containers
          );
      got = map secondOf [
        { password = "pw"; }
        {
          password = "pw";
          second-password = "new";
        }
      ];
    in
    got == [
      [
        null
        null
      ]
      [
        "second-password"
        "second-password"
      ]
    ]
    || throw "valkey second password: ${builtins.toJSON got}";

  # The three topology assertions fail with their messages and fixes; the
  # default shapes pass.
  valkey-assertions =
    let
      failing =
        sentinel: replicas: quorum:
        map (a: a.message) (
          builtins.filter (a: !a.assertion) (
            valkeyAttrs.assertions {
              config = {
                inherit replicas;
                sentinel = {
                  enabled = sentinel;
                  inherit quorum;
                };
              };
            }
          )
        );
      standaloneTwo = failing false 2 2;
      sentinelTwo = failing true 2 1;
      quorumAll = failing true 3 3;
    in
    (
      failing false 1 2 == [ ]
      && failing true 3 2 == [ ]
      &&
        standaloneTwo == [
          "replicas is 2 with sentinel.enabled = false; standalone Valkey runs one pod. Set replicas = 1, or sentinel.enabled = true for a primary with replicas and failover."
        ]
      &&
        sentinelTwo == [
          "replicas is 2 with Sentinel on; a failover needs a quorum of Sentinels after the primary's pod is lost, which takes at least 3 pods. Set replicas = 3 or more, or sentinel.enabled = false for one standalone pod."
        ]
      && builtins.length quorumAll == 1
      && lib.hasInfix "Set sentinel.quorum to at most 2, or raise replicas." (builtins.head quorumAll)
    )
    || throw "valkey assertions: ${builtins.toJSON { inherit standaloneTwo sentinelTwo quorumAll; }}";

  # The built-in maxmemory is 70% of the memory limit and absent without
  # one; the rendered valkey.conf carries it. A secret without the
  # `password` key fails the build.
  valkey-maxmemory-and-password-key =
    let
      defaultConf = valkeyConfOf (valkeyCluster { });
      noLimitConf = valkeyConfOf (valkeyCluster {
        config.resources.limits.memory = null;
      });
    in
    (
      conf.maxmemoryFor "512Mi" == "375809638"
      && conf.maxmemoryFor "1Gi" == "751619276"
      && conf.maxmemoryFor null == null
      && defaultConf == "appendonly yes\nmaxmemory 375809638\n"
      && noLimitConf == "appendonly yes\n"
      && evalFails (valkeyCluster {
        secretData.pass = "pw";
      })
    )
    || throw "valkey maxmemory: default ${builtins.toJSON defaultConf}, no limit ${builtins.toJSON noLimitConf}";

  # The exporter answers only for its own pod. `metrics.extraArgs` comes after
  # the package's flag, so it can turn `/scrape` on, and repeating the flag
  # does not pass it twice.
  valkey-exporter-scrape-endpoint-off =
    let
      argsWith =
        extraArgs:
        let
          pod =
            (byName "valkey" (
              ofKind "StatefulSet" (
                manifests (valkeyCluster {
                  config.metrics = { inherit extraArgs; };
                  extra.instances.monitoring.prometheus.package = prometheusStub;
                })
              )
            )).spec.template.spec;
        in
        (byContainer "metrics" pod).args;
      byContainer = name: pod: lib.findFirst (c: c.name == name) null pod.containers;
      off = "--disable-scrape-endpoint";
    in
    (
      argsWith [ ] == [ off ]
      && argsWith [ off ] == [ off ]
      &&
        argsWith [
          "${off}=false"
          "--include-system-metrics"
        ] == [
          off
          "${off}=false"
          "--include-system-metrics"
        ]
    )
    || throw "valkey exporter args: ${builtins.toJSON (argsWith [ ])}";

  # The StatefulSet carries the major.minor of the image tag, and nothing when
  # the tag names no version.
  valkey-data-version =
    let
      got =
        map
          (
            tag:
            dataVersionsOf (
              manifests (valkeyCluster {
                config.image = {
                  inherit tag;
                  digest = null;
                };
              })
            )
          )
          [
            "9.2.2-alpine"
            "9.1.5"
            "latest"
          ];
    in
    got == [
      { "StatefulSet/valkey" = "9.2"; }
      { "StatefulSet/valkey" = "9.1"; }
      { }
    ]
    || throw "valkey-data-version: ${builtins.toJSON got}";
}
