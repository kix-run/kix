# Tests for the harbor package's rendered environment and blob storage, on
# a cluster with stand-ins for the database, valkey, the blob claim, and a
# bucket.

{
  lib,
  eval,
  kixlib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  namesOf,
  dataVersionsOf,
  evalFails,
  netpolOn,
  prometheusStub,
  ...
}:

let
  harborPackage = import ../../../packages/stable/harbor;
  secretPackage = import ../../../packages/stable/secret;

  externalBucket = {
    url = "https://s3.example.net";
    bucket = "images";
    region = "eu-west-1";
  };

  # One Harbor in namespace `registry`. `bucket` is the out of a bucket
  # stand-in, null for none; `claim` adds the blob claim; `redis` adds
  # fields to the Redis stand-in's out.
  harborCluster =
    {
      config ? { },
      bucket ? null,
      claim ? bucket == null,
      redis ? { },
      modules ? [ ],
    }:
    mkCluster (
      modules
      ++ [
        (
          { ref, ... }:
          {
            instances.registry = {
              harbor = {
                package = harborPackage;
                config = {
                  externalURL = "https://harbor.example.com";
                }
                // config;
              };
              harbor-secrets = {
                package = secretPackage;
                aliases = [ "harborSecrets" ];
                config.stringData = lib.genAttrs [
                  "adminPassword"
                  "secretKey"
                  "coreSecret"
                  "jobserviceSecret"
                  "csrfKey"
                  "registryHttpSecret"
                  "registryPassword"
                  "tokenPrivateKey"
                ] (_: "test");
              };
              harbor-db.package =
                { ... }:
                {
                  meta = {
                    version = "test";
                    description = "database stub";
                    owner = "test";
                    defaultAliases = [ "database" ];
                  };
                  build =
                    { self, scope, ... }:
                    {
                      credentials = scope.mkSecret {
                        name = "harbor-db-credentials";
                        keys = [
                          "username"
                          "password"
                        ];
                        stringData = {
                          username = "harbor";
                          password = "pw";
                        };
                      };
                      root = {
                        resource = self.credentials;
                        out = {
                          host = "db.registry.svc";
                          port = "5432";
                          database = "registry";
                          username = "harbor";
                          tls = false;
                          credentials = self.credentials;
                        };
                      };
                    };
                };
              valkey = {
                package = eval.mkImport {
                  out = {
                    host = "valkey.example.net";
                    port = "6379";
                  }
                  // redis;
                };
                aliases = [ "redis" ];
              };
            }
            // lib.optionalAttrs claim {
              blobs = {
                package = eval.mkImport {
                  out.name = kixlib.untrackedRef {
                    name = "blobs";
                    kind = "PersistentVolumeClaim";
                  };
                };
                aliases = [ "storage" ];
              };
            }
            // lib.optionalAttrs (bucket != null) {
              images-key = {
                package = secretPackage;
                config.stringData = {
                  accessKeyId = "test";
                  secretAccessKey = "test";
                };
              };
              images = {
                aliases = [ "s3Bucket" ];
                package = eval.mkImport {
                  scope = "namespace";
                  out = bucket // {
                    credentials = ref.registry.images-key;
                  };
                };
              };
            };
          }
        )
      ]
    );

  registryOf =
    args:
    let
      all = manifests (harborCluster args);
      d = byName "harbor-registry" (ofKind "Deployment" all);
      container = n: lib.findFirst (c: c.name == n) null d.spec.template.spec.containers;
      cm = byName "harbor-registry" (ofKind "ConfigMap" all);
      core = byName "harbor-core" (ofKind "ConfigMap" all);
    in
    {
      inherit d;
      config = builtins.fromJSON cm.data."config.yml";
      env = map (e: e.name) (container "registry").env;
      ctlEnv = map (e: e.name) (container "registryctl").env;
      volumes = map (v: v.name) (d.spec.template.spec.volumes or [ ]);
      provider = core.data.REGISTRY_STORAGE_PROVIDER_NAME;
      policies = map (p: p.metadata.name) (ofKind "CiliumNetworkPolicy" all);
    };

  jobserviceEnv =
    config:
    let
      d = byName "harbor-jobservice" (
        ofKind "Deployment" (
          manifests (harborCluster {
            inherit config;
          })
        )
      );
      env = (builtins.head d.spec.template.spec.containers).env;
    in
    builtins.listToAttrs (map (e: lib.nameValuePair e.name (e.value or null)) env);
in
{
  # Only core migrates the database, so only core names the version. A patch
  # release can migrate too, so the version is the whole one.
  harbor-data-version =
    let
      got = dataVersionsOf (
        manifests (harborCluster {
          config.core.image = {
            tag = "v2.15.5";
            digest = null;
          };
        })
      );
    in
    got == {
      "Deployment/harbor-core" = "2.15.5";
    }
    || throw "harbor data versions: ${builtins.toJSON got}";

  # With a Redis server that serves TLS, every part connects over TLS:
  # `rediss` URLs for core, jobservice, and the exporter, and `enableTLS`
  # for the registry. Without it, no part does.
  harbor-redis-tls =
    let
      schemesOf =
        redis:
        let
          args = {
            inherit redis;
            modules = [ { instances.monitoring.prometheus.package = prometheusStub; } ];
            config.metrics.enabled = true;
          };
          envOf = d: lib.concatMap (c: c.env or [ ]) d.spec.template.spec.containers;
          urls = lib.filter (e: lib.hasInfix "REDIS_URL" e.name) (
            lib.concatMap envOf (ofKind "Deployment" (manifests (harborCluster args)))
          );
        in
        {
          urls = lib.listToAttrs (map (e: lib.nameValuePair e.name e.value) urls);
          registry = lib.filterAttrs (n: _: n == "enableTLS") (registryOf args).config.redis;
        };
      urlsWith = base: {
        HARBOR_REDIS_URL = "${base}/1";
        JOB_SERVICE_POOL_REDIS_URL = "${base}/1";
        _REDIS_URL_CORE = "${base}/0?idle_timeout_seconds=30";
        _REDIS_URL_REG = "${base}/2?idle_timeout_seconds=30";
      };
      got = {
        unset = schemesOf { };
        off = schemesOf { tls = false; };
        on = schemesOf { tls = true; };
        sentinel = schemesOf {
          tls = true;
          sentinel = {
            port = "26379";
            primarySet = "primary";
          };
        };
      };
      plain = {
        urls = urlsWith "redis://valkey.example.net:6379";
        registry = { };
      };
    in
    (
      got == {
        unset = plain;
        off = plain;
        on = {
          urls = urlsWith "rediss://valkey.example.net:6379";
          registry.enableTLS = true;
        };
        sentinel = {
          urls = urlsWith "rediss+sentinel://valkey.example.net:26379/primary";
          registry.enableTLS = true;
        };
      }
    )
    || throw "harbor redis TLS: ${builtins.toJSON got}";

  # Webhook and Slack notifications reach public addresses only, and
  # jobservice.env can widen that.
  harbor-webhook-egress-public-only =
    let
      default = jobserviceEnv { };
      widened = jobserviceEnv {
        jobservice.env = {
          HARBOR_WEBHOOK_EGRESS_POLICY = "block_restricted";
          HARBOR_WEBHOOK_EGRESS_ALLOWLIST = "hooks.internal.example";
        };
      };
    in
    (
      default.HARBOR_WEBHOOK_EGRESS_POLICY == "public_only"
      && !(default ? HARBOR_WEBHOOK_EGRESS_ALLOWLIST)
      && widened.HARBOR_WEBHOOK_EGRESS_POLICY == "block_restricted"
      && widened.HARBOR_WEBHOOK_EGRESS_ALLOWLIST == "hooks.internal.example"
    )
    || throw "harbor webhook egress: ${builtins.toJSON { inherit default widened; }}";

  # With a bucket, the registry stores layers in it with the S3 driver, the
  # key arrives as environment variables, redirects are off unless
  # registry.settings turns them on, and two pods share the bucket. Without
  # one, nothing changes from the claim.
  harbor-s3-storage =
    let
      claim = registryOf { };
      onBucket = registryOf { bucket = externalBucket; };
      redirecting = registryOf {
        bucket = externalBucket;
        config.registry.settings.storage.redirect.disable = false;
      };
      two = registryOf {
        bucket = externalBucket;
        config.registry.replicas = 3;
      };
      keys = [
        "REGISTRY_STORAGE_S3_ACCESSKEY"
        "REGISTRY_STORAGE_S3_SECRETKEY"
      ];
    in
    (
      claim.config.storage.filesystem.rootdirectory == "/storage"
      && claim.config.storage.redirect.disable == false
      && claim.d.spec.replicas == 1
      && claim.d.spec.strategy.type == "Recreate"
      && builtins.elem "registry-data" claim.volumes
      && claim.provider == "filesystem"
      && !(onBucket.config.storage ? filesystem)
      &&
        onBucket.config.storage.s3 == {
          bucket = "images";
          region = "eu-west-1";
          regionendpoint = "https://s3.example.net";
          secure = true;
        }
      && onBucket.config.storage.redirect.disable == true
      && lib.all (k: builtins.elem k onBucket.env && builtins.elem k onBucket.ctlEnv) keys
      && !(builtins.elem "registry-data" onBucket.volumes)
      # The test cluster's availability is above `none`.
      && onBucket.d.spec.replicas == 2
      && onBucket.provider == "s3"
      && redirecting.config.storage.redirect.disable == false
      && two.d.spec.replicas == 3
      && two.d.spec.strategy.type == "RollingUpdate"
    )
    || throw "harbor s3 storage: ${builtins.toJSON { inherit (onBucket) config env volumes; }}";

  # `out.bucketEndpoint` is the host and port of the bucket's URL, whatever
  # its `pathStyle` says, because the registry supports path style only. It
  # is null on the claim. A bucket inside the cluster keeps the URL's string
  # context, so a reader still depends on it.
  harbor-bucket-endpoint =
    let
      instanceOf = args: (harborCluster args).instances.registry.harbor;
      endpointOf = args: (instanceOf args).out.bucketEndpoint;
      virtualHosted = {
        bucket = externalBucket // {
          pathStyle = false;
        };
      };
      withPort = endpointOf {
        bucket = externalBucket // {
          url = "http://s3.example.net:9000";
          pathStyle = true;
        };
      };
      store = builtins.toFile "store" "";
      inCluster = endpointOf {
        bucket = externalBucket // {
          url = builtins.appendContext "http://s3.store.svc.cluster.local:3900" (builtins.getContext store);
        };
      };
      got = {
        unset = endpointOf { bucket = externalBucket; };
        virtualHosted = endpointOf virtualHosted;
        inherit withPort;
        claim = endpointOf { };
      };
    in
    (
      got == {
        unset = {
          host = "s3.example.net";
          port = 443;
        };
        virtualHosted = {
          host = "s3.example.net";
          port = 443;
        };
        withPort = {
          host = "s3.example.net";
          port = 9000;
        };
        claim = null;
      }
      # The registry's own address is the same host.
      && (registryOf virtualHosted).config.storage.s3.regionendpoint == "https://s3.example.net"
      && inCluster.port == 3900
      && builtins.hasContext inCluster.host
    )
    || throw "harbor bucket endpoint: ${builtins.toJSON got}";

  # The build refuses a bucket that expires objects, a key that cannot read
  # or write, a bucket beside the claim, neither, several pods on the claim,
  # the driver's connection settings in registry.settings, and, under
  # enforced policy, a cluster host that no Kix instance provides.
  harbor-s3-storage-refusals =
    let
      # The failed messages of the package's deps.s3Bucket assertions for a
      # bucket with `out`. A build refusal throws, and tryEval loses its
      # message, so those cases only check that the build fails.
      bucketMessages =
        out:
        let
          attrs = eval.callPackagePhase1 {
            package = harborPackage;
            scope = {
              instanceName = "harbor";
              namespaceName = "registry";
            };
          };
        in
        map (a: a.message) (
          builtins.filter (a: !a.assertion) (
            attrs.deps.s3Bucket.assertions {
              out =
                externalBucket
                // {
                  credentials.out.keyRef = key: { inherit key; };
                }
                // out;
            }
          )
        );
      says = fragment: messages: builtins.any (lib.hasInfix fragment) messages;
    in
    (
      says "deletes every object 30 days after it was written" (bucketMessages {
        expireAfterDays = 30;
      })
      && says "cannot read from its bucket" (bucketMessages {
        permissions.read = false;
      })
      && says "cannot write to its bucket" (bucketMessages {
        permissions.write = false;
      })
      &&
        bucketMessages {
          permissions = {
            read = true;
            write = true;
          };
        } == [ ]
      && evalFails (harborCluster {
        bucket = externalBucket // {
          expireAfterDays = 30;
        };
      })
      && evalFails (harborCluster {
        bucket = externalBucket // {
          permissions.read = false;
        };
      })
      && evalFails (harborCluster {
        bucket = externalBucket // {
          permissions.write = false;
        };
      })
      && evalFails (harborCluster {
        bucket = externalBucket;
        claim = true;
      })
      && evalFails (harborCluster {
        claim = false;
      })
      && evalFails (harborCluster {
        config.registry.replicas = 2;
      })
      && evalFails (harborCluster {
        bucket = externalBucket;
        config.registry.settings.storage.s3.bucket = "other";
      })
      && evalFails (harborCluster {
        config.registry.settings.storage.s3.bucket = "other";
      })
      # distribution reads `tag` as a second storage driver.
      && evalFails (harborCluster {
        config.registry.settings.storage.tag.concurrencylimit = 4;
      })
      && evalFails (harborCluster {
        bucket = externalBucket // {
          url = "http://s3.store.svc.cluster.local:9000";
        };
        modules = [ netpolOn ];
      })
      && !evalFails (harborCluster {
        bucket = externalBucket // {
          expireAfterDays = null;
          permissions = {
            read = true;
            write = true;
          };
        };
        config.registry.settings.storage.s3.chunksize = 10485760;
      })
    )
    || throw "harbor s3 storage: a refusal did not fail";

  # With metrics on, the registry's debug listener answers on loopback, and
  # only the `metrics` container has a metrics port. Without metrics there
  # is neither.
  harbor-registry-debug-loopback =
    let
      containersOf = r: map (c: c.name) r.d.spec.template.spec.containers;
      portsOf =
        r:
        lib.concatMap (
          c: map (p: "${c.name}:${toString p.containerPort}") (c.ports or [ ])
        ) r.d.spec.template.spec.containers;
      configMapOf = args: byName "harbor-registry" (ofKind "ConfigMap" (manifests (harborCluster args)));
      withPrometheus = {
        modules = [ { instances.monitoring.prometheus.package = prometheusStub; } ];
        config.metrics.enabled = true;
      };
      off = registryOf { };
      on = registryOf withPrometheus;
      nginx = (configMapOf withPrometheus).data."metrics-nginx.conf";
      got = {
        off = {
          debug = off.config.http.debug or null;
          containers = containersOf off;
          ports = portsOf off;
          files = builtins.attrNames (configMapOf { }).data;
        };
        on = {
          inherit (on.config.http) debug;
          containers = containersOf on;
          ports = portsOf on;
        };
      };
    in
    (
      got == {
        off = {
          debug = null;
          containers = [
            "registry"
            "registryctl"
          ];
          ports = [
            "registry:5000"
            "registryctl:8080"
          ];
          files = [
            "config.yml"
            "ctl-config.yml"
          ];
        };
        on = {
          debug = {
            addr = "127.0.0.1:8002";
            prometheus = {
              enabled = true;
              path = "/metrics";
            };
          };
          containers = [
            "registry"
            "registryctl"
            "metrics"
          ];
          ports = [
            "registry:5000"
            "registryctl:8080"
            "metrics:8001"
          ];
        };
      }
      && lib.hasInfix "location = /metrics {" nginx
      && lib.hasInfix "proxy_pass http://127.0.0.1:8002/metrics;" nginx
    )
    || throw "harbor registry debug listener: ${builtins.toJSON got}";

  # Each part may reach the world only on the ports it needs, in its
  # `-outside` policy: core and jobservice on 443 unless `outsidePorts` says
  # otherwise, the registry on 443 only
  # with registry.settings, portal and exporter never. Every part that reads
  # a bucket outside the cluster also gets the bucket's port. Redirects to a
  # host inside the cluster are refused.
  harbor-outside-egress =
    let
      # The world ports of each `-outside` policy, by part.
      outsideOf =
        args:
        let
          all = manifests (harborCluster (args // { modules = [ netpolOn ]; }));
          outside = builtins.filter (p: lib.hasSuffix "-outside" p.metadata.name) (
            ofKind "CiliumNetworkPolicy" all
          );
        in
        builtins.listToAttrs (
          map (p: {
            name = lib.removeSuffix "-outside" (lib.removePrefix "harbor-" p.metadata.name);
            value = builtins.sort builtins.lessThan (
              lib.concatMap (r: map (port: port.port) (r.ports or [ ])) p.spec.egress
            );
          }) outside
        );
      onClaim = outsideOf { };
      withSettings = outsideOf { config.registry.settings.notifications.endpoints = [ ]; };
      withProxy = outsideOf {
        config.registry.settings.proxy.remoteurl = "https://registry-1.docker.io";
      };
      withLogLevel = outsideOf { config.registry.settings.log.level = "debug"; };
      withMetrics = outsideOf { config.metrics.enabled = true; };
      withPorts = outsideOf {
        config.core.outsidePorts = [
          443
          514
        ];
        config.jobservice.outsidePorts = [ ];
      };
      closed = {
        core.outsidePorts = [ ];
        jobservice.outsidePorts = [ ];
      };
      bucketOn =
        url: config:
        outsideOf {
          bucket = externalBucket // {
            inherit url;
          };
          inherit config;
        };
      other = bucketOn "http://s3.example.net:9000" { };
      standard = bucketOn "https://s3.example.net" { };
      redirecting = bucketOn "http://s3.example.net:9000" {
        registry.settings.storage.redirect.disable = false;
      };
      closedRedirecting = bucketOn "http://s3.example.net:9000" (
        closed // { registry.settings.storage.redirect.disable = false; }
      );
    in
    (
      onClaim == {
        core = [ 443 ];
        jobservice = [ 443 ];
      }
      &&
        withSettings == {
          core = [ 443 ];
          jobservice = [ 443 ];
          registry = [ 443 ];
        }
      && withProxy == withSettings
      && withLogLevel == onClaim
      && withMetrics == onClaim
      &&
        withPorts == {
          core = [
            443
            514
          ];
        }
      && outsideOf { config = closed; } == { }
      &&
        closedRedirecting == {
          core = [ 9000 ];
          jobservice = [ 9000 ];
          registry = [ 9000 ];
        }
      &&
        other == {
          core = [ 443 ];
          jobservice = [ 443 ];
          registry = [ 9000 ];
        }
      &&
        standard == {
          core = [ 443 ];
          jobservice = [ 443 ];
          registry = [ 443 ];
        }
      &&
        redirecting == {
          core = [
            443
            9000
          ];
          jobservice = [
            443
            9000
          ];
          registry = [ 9000 ];
        }
      && evalFails (harborCluster {
        bucket = externalBucket // {
          url = "http://s3.store.svc.cluster.local:9000";
        };
        config.registry.settings.storage.redirect.disable = false;
      })
    )
    || throw "harbor outside egress: ${
      builtins.toJSON {
        inherit
          onClaim
          withSettings
          withMetrics
          withPorts
          closedRedirecting
          other
          standard
          redirecting
          ;
      }
    }";

  # The pull-only address: with its host set and a Gateway, a second
  # HTTPRoute serves GET and HEAD on /v2/ and GET on /service/token and
  # nothing else; without a host there is no second route; with an Ingress
  # the build refuses it.
  harbor-pull-only-route =
    let
      gatewayImport = {
        package = eval.mkImport {
          out = {
            gatewayRef = {
              name = "edge";
              namespace = "gwns";
            };
            listeners = [
              {
                name = "http";
                port = 80;
                protocol = "HTTP";
                allowedRoutes.namespaces.from = "All";
              }
            ];
            podSelector."app.kubernetes.io/name" = "proxy";
            podNamespace = "gwns";
            public = true;
          };
        };
        aliases = [ "gateway" ];
      };
      routesOf =
        config:
        ofKind "HTTPRoute" (
          manifests (harborCluster {
            config = {
              ingress.host = "harbor.example.com";
            }
            // config;
            modules = [ { instances.registry.edge = gatewayImport; } ];
          })
        );
      on = byName "harbor-pullonly" (routesOf {
        pullonly.ingress.host = "pull.example.com";
      });
      matchesOf = rule: map (m: "${m.method or "ANY"} ${m.path.type} ${m.path.value}") rule.matches;
      onNginx =
        config:
        harborCluster {
          config = {
            ingress.host = "harbor.example.com";
          }
          // config;
          modules = [
            {
              instances.ingress.ingress-nginx.package = import ../../../packages/experimental/ingress-nginx;
            }
          ];
        };
    in
    (
      on.spec.hostnames == [ "pull.example.com" ]
      &&
        map matchesOf on.spec.rules == [
          [
            "GET PathPrefix /v2/"
            "HEAD PathPrefix /v2/"
          ]
          [ "GET Exact /service/token" ]
        ]
      &&
        map (r: map (b: b.name) r.backendRefs) on.spec.rules == [
          [ "harbor-core" ]
          [ "harbor-core" ]
        ]
      && byName "harbor-pullonly" (routesOf { }) == null
      && evalFails (onNginx {
        pullonly.ingress.host = "pull.example.com";
      })
      # The control: on ingress-nginx without a pull-only host, Harbor builds
      # its Ingress.
      && byName "harbor" (ofKind "Ingress" (manifests (onNginx { }))) != null
    )
    || throw "harbor pull-only route: ${builtins.toJSON on}";

  # Harbor can have an Ingress and an HTTPRoute at the same time. Its
  # pull-only route cannot, so it needs deps.pullonlyGateway then, and
  # without a pull-only host it asks for no choice.
  harbor-both-ways =
    let
      gatewayImport = {
        package = eval.mkImport {
          out = {
            gatewayRef = {
              name = "edge";
              namespace = "edge-system";
            };
            listeners = [
              {
                name = "http";
                port = 80;
                protocol = "HTTP";
                allowedRoutes.namespaces.from = "All";
              }
            ];
          };
        };
      };
      cluster =
        config: pullonlyGateway:
        harborCluster {
          config = lib.recursiveUpdate {
            ingress = {
              host = "harbor.example.com";
              primary = "gateway";
            };
          } config;
          modules = [
            (
              { ref, ... }:
              {
                instances.registry = {
                  edge = gatewayImport // {
                    aliases = [ "gateway" ];
                  };
                  pull = gatewayImport // {
                    aliases = [ ];
                  };
                  harbor.deps = lib.optionalAttrs pullonlyGateway { pullonlyGateway = ref.registry.pull; };
                };
                instances.ingress.ingress-nginx.package = import ../../../packages/experimental/ingress-nginx;
              }
            )
          ];
        };
      pullonly.pullonly.ingress.host = "pull.example.com";
      ms = manifests (cluster { } false);
      split = manifests (cluster pullonly true);
    in
    (
      namesOf (ofKind "Ingress" ms) == [ "harbor" ]
      && namesOf (ofKind "HTTPRoute" ms) == [ "harbor" ]
      && namesOf (ofKind "Ingress" split) == [ "harbor" ]
      && builtins.length (ofKind "HTTPRoute" split) == 2
      && evalFails (cluster pullonly false)
      && evalFails (cluster { ingress.primary = null; } false)
    )
    || throw "harbor both ways: ${builtins.toJSON (map (r: r.metadata) (ofKind "HTTPRoute" split))}";

  # deps.pullonlyGateway carries the pull-only route alone, and the full
  # Harbor stays on deps.gateway or deps.ingressNginx. Sharing one Gateway
  # warns. `out.pullonlyRoute` names the route, null without a host.
  harbor-pull-only-gateway =
    let
      gatewayImport = name: aliases: {
        package = eval.mkImport {
          out = {
            gatewayRef = {
              inherit name;
              namespace = "gwns";
            };
            listeners = [
              {
                name = "http";
                port = 80;
                protocol = "HTTP";
                allowedRoutes.namespaces.from = "All";
              }
            ];
            podSelector."app.kubernetes.io/name" = name;
            podNamespace = "gwns";
          };
        };
        inherit aliases;
      };
      cluster =
        {
          full,
          pullonly ? true,
        }:
        harborCluster {
          config = {
            ingress.host = "harbor.example.com";
          }
          // lib.optionalAttrs pullonly { pullonly.ingress.host = "pull.example.com"; };
          modules = [
            (
              { ref, ... }:
              {
                instances.registry = {
                  public = gatewayImport "public" [ ];
                  harbor.deps.pullonlyGateway = lib.mkIf (full != "shared") ref.registry.public;
                };
              }
            )
          ]
          ++ (
            if full == "gateway" then
              [ { instances.registry.internal = gatewayImport "internal" [ "gateway" ]; } ]
            else if full == "shared" then
              [ { instances.registry.public.aliases = lib.mkForce [ "gateway" ]; } ]
            else
              [
                {
                  instances.ingress.ingress-nginx.package = import ../../../packages/experimental/ingress-nginx;
                }
              ]
          );
        };
      parentsOf =
        c: name: map (r: r.name) (byName name (ofKind "HTTPRoute" (manifests c))).spec.parentRefs;
      warningsOf =
        c:
        builtins.filter (lib.hasPrefix "package.harbor.") (
          map (w: w.rule or "") c.instances.registry.harbor._diagnostics.warnings
        );
      split = cluster { full = "gateway"; };
      onIngress = cluster { full = "ingress"; };
      shared = cluster {
        full = "shared";
      };
      sameTwice = harborCluster {
        config = {
          ingress.host = "harbor.example.com";
          pullonly.ingress.host = "pull.example.com";
        };
        modules = [
          (
            { ref, ... }:
            {
              instances.registry = {
                public = gatewayImport "public" [ "gateway" ];
                harbor.deps.pullonlyGateway = ref.registry.public;
              };
            }
          )
        ];
      };
      sharedNoPullonly = cluster {
        full = "shared";
        pullonly = false;
      };
    in
    (
      parentsOf split "harbor" == [ "internal" ]
      && parentsOf split "harbor-pullonly" == [ "public" ]
      && warningsOf split == [ ]
      && parentsOf onIngress "harbor-pullonly" == [ "public" ]
      && byName "harbor" (ofKind "Ingress" (manifests onIngress)) != null
      && byName "harbor" (ofKind "HTTPRoute" (manifests onIngress)) == null
      && warningsOf shared == [ "package.harbor.pullonlySharesGateway" ]
      && warningsOf sharedNoPullonly == [ ]
      && warningsOf sameTwice == [ "package.harbor.pullonlySharesGateway" ]
      && split.instances.registry.harbor.out.pullonlyRoute == "harbor-pullonly"
      && sharedNoPullonly.instances.registry.harbor.out.pullonlyRoute == null
    )
    || throw "harbor pull-only gateway: ${
      builtins.toJSON {
        split = warningsOf split;
        shared = warningsOf shared;
      }
    }";
}
