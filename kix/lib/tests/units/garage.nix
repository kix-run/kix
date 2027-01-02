# Tests for the garage and garage-bucket packages and the s3Bucket
# contract: the replica count and replication factor at each availability
# level, the rendered garage.toml, the layout Job's inputs, the refusals of
# `replicas`, `settings`, and `env`, each beside a positive control, the
# second instance a cluster refuses, the alerts, and garage-bucket's Job,
# key copy, lifecycle rules, out, and policy, with two same-named buckets in
# two namespaces.

{
  lib,
  kixlib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  alertRulesOf,
  allSelect,
  prometheusStub,
  netpolOn,
  multiZone,
  kixKeys,
  ...
}:

let
  garagePackage = import ../../../packages/experimental/garage;
  bucketPackage = import ../../../packages/experimental/garage-bucket;
  secretPackage = import ../../../packages/stable/secret;
  secretRefPackage = import ../../../packages/stable/secret-ref;
  contract = kixlib.contracts.s3Bucket;

  levels = {
    none.cluster.availability.default = "none";
    zone = lib.recursiveUpdate multiZone { cluster.availability.default = "zone"; };
  };

  # A consumer that writes what it reads from its `s3Bucket` dependency
  # into its environment.
  consumerPackage = {
    meta = {
      description = "S3 consumer stand-in";
      owner = "app-team";
    };
    deps.s3Bucket.assertions = contract.assertions;
    build =
      {
        self,
        scope,
        kix,
        s3Bucket,
        ...
      }:
      {
        deployment = scope.mkDeployment {
          name = scope.instanceName;
          availability.max = "none";
          spec = {
            replicas = 1;
            selector.matchLabels = scope.selectorLabels;
            template.spec.containers = [
              {
                name = "consumer";
                image = "example.com/consumer:1";
                env = kix.mkEnvVars {
                  S3_ENDPOINT = s3Bucket.out.url;
                  S3_BUCKET = s3Bucket.out.bucket;
                  S3_REGION = s3Bucket.out.region;
                  AWS_ACCESS_KEY_ID = s3Bucket.out.credentials.out.keyRef "accessKeyId";
                };
              }
            ];
          };
        };
        root = self.deployment;
      };
  };

  sopsKey = {
    package = secretPackage;
    config = {
      source = ./garage.nix;
      keys = [
        "accessKeyId"
        "secretAccessKey"
      ];
    };
  };

  # `garage` in `storage` with `config` at `level`, its two secrets unless
  # `secrets` is false, plus `modules`.
  garageCluster =
    {
      config ? { },
      level ? "none",
      secrets ? true,
      modules ? [ ],
    }:
    mkCluster (
      [
        levels.${level}
        {
          instances.storage = {
            garage = {
              package = garagePackage;
              inherit config;
            };
          }
          // lib.optionalAttrs secrets {
            garage-rpc = {
              package = secretPackage;
              aliases = [ "rpcSecret" ];
              config.stringData.secret = lib.fixedWidthString 64 "0" "";
            };
            garage-admin = {
              package = secretPackage;
              aliases = [ "adminToken" ];
              config.stringData.token = "admin-token";
            };
          };
        }
      ]
      ++ modules
    );

  # A garage-bucket `media` with `config` and key `key` in each namespace
  # of `namespaces`, each beside a consumer.
  withBuckets =
    {
      namespaces ? [ "apps" ],
      config ? { },
      key ? sopsKey,
      modules ? [ ],
    }:
    garageCluster {
      modules = [
        netpolOn
        (
          { ref, ... }:
          {
            instances = lib.genAttrs namespaces (ns: {
              media = {
                package = bucketPackage;
                deps.garage = ref.storage.garage;
                deps.accessKey = ref.${ns}.media-key;
                inherit config;
              };
              media-key = key;
              # Named per namespace: two consumers named alike that reach
              # one Service get one policy name in its namespace.
              "consumer-${ns}" = {
                package = consumerPackage;
                deps.s3Bucket = ref.${ns}.media;
              };
            });
          }
        )
      ]
      ++ modules;
    };

  inNs = ns: builtins.filter (m: (m.metadata.namespace or null) == ns);
  stsOf = all: byName "garage" (ofKind "StatefulSet" (inNs "storage" all));
  tomlOf = all: (byName "garage-config" (ofKind "ConfigMap" (inNs "storage" all))).data."garage.toml";
  envOf = c: lib.listToAttrs (map (e: lib.nameValuePair e.name e) c.env);
  jobEnv =
    name: all: envOf (builtins.head (byName name (ofKind "Job" all)).spec.template.spec.containers);
in
{
  # Three pods with factor 3 at `none` and at `zone` alike, so a change of
  # level never changes the factor; at `zone` spread across zones, with a
  # PodDisruptionBudget. One pod with factor 1 only by `replicas = 1`.
  # garage.toml reads back through builtins.fromTOML. The layout Job is told
  # the pod count, the factor, the data volume's size in bytes, the pods'
  # selector, and the zone label, talks to pod 0 through the headless
  # Service, which carries the admin port, and may only get and list pods
  # and get nodes.
  garage-topology =
    let
      noneAll = manifests (garageCluster { });
      oneAll = manifests (garageCluster {
        config.replicas = 1;
      });
      threeAll = manifests (garageCluster {
        level = "zone";
      });
      one = stsOf oneAll;
      three = stsOf threeAll;
      oneToml = builtins.fromTOML (tomlOf oneAll);
      threeToml = builtins.fromTOML (tomlOf threeAll);
      layout = jobEnv "garage-layout" threeAll;
    in
    (
      (stsOf noneAll).spec.replicas == 3
      && (builtins.fromTOML (tomlOf noneAll)).replication_factor == 3
      && one.spec.replicas == 1
      && oneToml.replication_factor == 1
      && three.spec.replicas == 3
      && threeToml.replication_factor == 3
      && three.spec.template.spec ? topologySpreadConstraints
      && ofKind "PodDisruptionBudget" (inNs "storage" threeAll) != [ ]
      &&
        threeToml.kubernetes_discovery == {
          namespace = "storage";
          service_name = "garage";
          skip_crd = true;
        }
      && threeToml.s3_api.s3_region == "garage"
      && threeToml.metadata_auto_snapshot_interval == "6h"
      && !(threeToml.admin ? metrics_token)
      && layout.REPLICAS.value == "3"
      && layout.REPLICATION_FACTOR.value == "3"
      && layout.CAPACITY.value == toString (10 * 1024 * 1024 * 1024)
      && layout.NODE_PREFIX.value == "garage-"
      && layout.POD_SELECTOR.value == "app.kubernetes.io/instance=garage,app.kubernetes.io/name=garage"
      # The layout Job reads the pods' nodes and nothing else.
      &&
        (byName "garage-layout" (ofKind "Role" threeAll)).rules == [
          {
            apiGroups = [ "" ];
            resources = [ "pods" ];
            verbs = [
              "get"
              "list"
            ];
          }
        ]
      && layout.ZONE_LABEL.value == "topology.kubernetes.io/zone"
      && layout.GARAGE_ADMIN_URL.value == "http://garage-0.garage-headless.storage.svc.cluster.local:3903"
      && map (p: p.port) (byName "garage-headless" (ofKind "Service" threeAll)).spec.ports == [ 3903 ]
      &&
        (byName "garage-storage-layout-nodes" (ofKind "ClusterRole" threeAll)).rules == [
          {
            apiGroups = [ "" ];
            resources = [ "nodes" ];
            verbs = [ "get" ];
          }
        ]
      && byName "garagenodes.deuxfleurs.fr" (ofKind "CustomResourceDefinition" threeAll) != null
    )
    || throw "garage topology: ${
      builtins.toJSON {
        inherit oneToml threeToml;
        replicas = [
          one.spec.replicas
          three.spec.replicas
        ];
      }
    }";

  # Two replicas are refused, three are not. A locked garage.toml key and a
  # package-owned variable are refused, beside a free key and variable that
  # reach the config and the container. Without s3_region the build fails;
  # a new region reaches `out.region`. Without rpcSecret the build fails.
  garage-refusals =
    let
      tuned = garageCluster {
        config = {
          settings = {
            block_size = "10M";
            s3_api.s3_region = "eu-west-1";
          };
          env.RUST_LOG = "garage=debug";
        };
      };
      tunedAll = manifests tuned;
      toml = builtins.fromTOML (tomlOf tunedAll);
      env = envOf (builtins.head (stsOf tunedAll).spec.template.spec.containers);
    in
    (
      evalFails (garageCluster {
        config.replicas = 2;
      })
      && !evalFails (garageCluster {
        config.replicas = 3;
      })
      && evalFails (garageCluster {
        config.settings.replication_factor = 2;
      })
      && evalFails (garageCluster {
        config.settings.admin.metrics_token = "x";
      })
      && evalFails (garageCluster {
        config.settings.s3_api.s3_region = null;
      })
      && evalFails (garageCluster {
        config.env.GARAGE_RPC_SECRET_FILE = "/x";
      })
      && evalFails (garageCluster {
        secrets = false;
      })
      && toml.block_size == "10M"
      && toml.s3_api.s3_region == "eu-west-1"
      && toml.s3_api.api_bind_addr == "[::]:3900"
      && env.RUST_LOG.value == "garage=debug"
      && tuned.instances.storage.garage.out.region == "eu-west-1"
    )
    || throw "garage refusals: ${builtins.toJSON toml}";

  # A second instance in another namespace, with secrets of its own, is
  # refused: both would render the cluster-wide GarageNode definition.
  garage-one-per-cluster =
    let
      second = {
        instances.backup = {
          garage.package = garagePackage;
          garage-rpc = {
            package = secretPackage;
            aliases = [ "rpcSecret" ];
            config.stringData.secret = lib.fixedWidthString 64 "1" "";
          };
          garage-admin = {
            package = secretPackage;
            aliases = [ "adminToken" ];
            config.stringData.token = "other-token";
          };
        };
      };
    in
    !evalFails (garageCluster { })
    && evalFails (garageCluster {
      modules = [ second ];
    });

  # With a Prometheus provider every alert is scoped to the admin Service's
  # series; without one none renders.
  garage-alerts =
    let
      withProm = manifests (garageCluster {
        modules = [ { instances.monitoring.prometheus.package = prometheusStub; } ];
      });
      rules = alertRulesOf "PrometheusRule" "garage" withProm;
    in
    (
      rules != null
      &&
        lib.attrNames rules == [
          "GarageMetricsAbsent"
          "GarageNodeDisconnected"
          "GarageResyncErrors"
          "GarageUnavailable"
        ]
      && allSelect ''namespace="storage",service="garage-admin"'' rules
      && alertRulesOf "PrometheusRule" "garage" (manifests (garageCluster { })) == null
    )
    || throw "garage alerts: ${builtins.toJSON rules}";

  # Two buckets named `media` in two namespaces get a Job, a script, and a
  # key copy each in Garage's namespace, named for their own namespace, and
  # buckets named likewise. The Job is told the lifecycle rule and the
  # permissions. The consumer reads the S3 endpoint and its own key, and is
  # let in to the S3 port only; the Jobs reach the admin port.
  garage-bucket-two-namespaces =
    let
      cluster = withBuckets {
        namespaces = [
          "apps"
          "web"
        ];
        config = {
          lifecycle.expireAfterDays = 7;
          permissions.owner = true;
        };
      };
      all = manifests cluster;
      storage = inNs "storage" all;
      appsJob = jobEnv "media-apps-bucket" storage;
      # The bucket Job waits for the layout: before it, Garage answers
      # "Layout not ready".
      layoutHash = builtins.unsafeDiscardStringContext cluster.instances.storage.garage.raw.layoutJob.out.identityHash;
      waitsForLayout = lib.hasInfix layoutHash (
        (byName "media-apps-bucket" (ofKind "Job" storage)).metadata.annotations.${kixKeys.dependsOn} or ""
      );
      webJob = jobEnv "media-web-bucket" storage;
      consumer = envOf (
        builtins.head (byName "consumer-apps" (ofKind "Deployment" (inNs "apps" all)))
          .spec.template.spec.containers
      );
      ingressPorts =
        prefix:
        lib.sort lib.lessThan (
          lib.concatMap (p: lib.concatMap (i: map (x: x.port) (i.ports or [ ])) p.spec.ingress) (
            builtins.filter (m: lib.hasPrefix prefix m.metadata.name) (ofKind "CiliumNetworkPolicy" storage)
          )
        );
    in
    (
      waitsForLayout
      && appsJob.BUCKET.value == "apps-media"
      && webJob.BUCKET.value == "web-media"
      && appsJob.ACCESS_KEY_ID.valueFrom.secretKeyRef.name == "media-apps-access-key"
      && webJob.ACCESS_KEY_ID.valueFrom.secretKeyRef.name == "media-web-access-key"
      && byName "media-apps-access-key" (ofKind "Secret" storage) != null
      && appsJob.GARAGE_ADMIN_TOKEN.valueFrom.secretKeyRef.name == "garage-admin"
      && appsJob.GARAGE_ADMIN_URL.value == "http://garage-admin.storage.svc.cluster.local:3903"
      &&
        builtins.fromJSON appsJob.LIFECYCLE_RULES.value == [
          {
            ID = "kix";
            Status = "Enabled";
            Expiration.Days = 7;
          }
        ]
      &&
        builtins.fromJSON appsJob.PERMISSIONS.value == {
          read = true;
          write = true;
          owner = true;
        }
      && consumer.S3_ENDPOINT.value == "http://garage.storage.svc.cluster.local:3900"
      && consumer.S3_BUCKET.value == "apps-media"
      && consumer.S3_REGION.value == "garage"
      && consumer.AWS_ACCESS_KEY_ID.valueFrom.secretKeyRef.name == "media-key"
      && ingressPorts "apps-consumer-apps-deployment-consumer-apps-to-" == [ 3900 ]
      && ingressPorts "media-job-media-apps-bucket-to-" == [ 3903 ]
    )
    || throw "garage-bucket: ${
      builtins.toJSON {
        inherit appsJob consumer;
        consumerPorts = ingressPorts "apps-consumer-apps-deployment-consumer-apps-to-";
      }
    }";

  # Without lifecycle options the Job clears the rules. A key from a
  # secret-ref renders no copy: the Job reads the one the site writes. A
  # bucket name Garage refuses fails the build, beside a valid one.
  garage-bucket-key-sources =
    let
      refAll = manifests (withBuckets {
        key = {
          package = secretRefPackage;
          config.keys = [
            "accessKeyId"
            "secretAccessKey"
          ];
        };
      });
      job = jobEnv "media-apps-bucket" refAll;
    in
    (
      job.LIFECYCLE_RULES.value == "[]"
      && job.SECRET_ACCESS_KEY.valueFrom.secretKeyRef.name == "media-apps-access-key"
      && byName "media-apps-access-key" (ofKind "Secret" refAll) == null
      && evalFails (withBuckets {
        config.bucket = "Media_Files";
      })
      && !evalFails (withBuckets {
        config.bucket = "media.files-2";
      })
    )
    || throw "garage-bucket key sources: ${builtins.toJSON job}";

  # Two instances may write one bucket when they set the same lifecycle rules.
  # One that only reads sets none.
  garage-bucket-two-writers =
    let
      second =
        config:
        withBuckets {
          config = {
            bucket = "media";
            lifecycle.expireAfterDays = 7;
          };
          modules = [
            (
              { ref, ... }:
              {
                instances.apps.second = {
                  package = bucketPackage;
                  deps.garage = ref.storage.garage;
                  deps.accessKey = ref.apps.media-key;
                  config = {
                    bucket = "media";
                  }
                  // config;
                };
              }
            )
          ];
        };
    in
    (
      evalFails (second { })
      && !evalFails (second {
        lifecycle.expireAfterDays = 7;
      })
      && !evalFails (second {
        permissions.write = false;
      })
    )
    || throw "garage-bucket: two writers with other rules were accepted, or two that agree were refused";

  # The bucket's out passes the s3Bucket contract, path style included. A
  # writer publishes its expiry, null without one; a read-only instance
  # cannot see the writer's rule and leaves `expireAfterDays` out.
  garage-bucket-contract =
    let
      outWith = config: (withBuckets { inherit config; }).instances.apps.media.out;
      out = outWith { };
      expiring = outWith { lifecycle.expireAfterDays = 7; };
      reader = outWith { permissions.write = false; };
    in
    (
      contract.problems out == [ ]
      && out.pathStyle
      && out ? expireAfterDays
      && out.expireAfterDays == null
      && expiring.expireAfterDays == 7
      && !(reader ? expireAfterDays)
      && contract.problems reader == [ ]
    )
    || throw "garage-bucket out: ${
      builtins.toJSON {
        out = out.expireAfterDays or "absent";
        expiring = expiring.expireAfterDays or "absent";
        reader = reader.expireAfterDays or "absent";
      }
    }";

  # Instances may share a bucket: one writer and any number of readers
  # evaluate. `lifecycle` on a reader fails the build, beside readers
  # without it. A reader's Job leaves the lifecycle rules alone.
  garage-bucket-shared =
    let
      shared =
        instances:
        garageCluster {
          modules = [
            (
              { ref, ... }:
              {
                instances.apps =
                  lib.mapAttrs (_: config: {
                    package = bucketPackage;
                    deps.garage = ref.storage.garage;
                    deps.accessKey = ref.apps.media-key;
                    config = {
                      bucket = "media";
                    }
                    // config;
                  }) instances
                  // {
                    media-key = sopsKey;
                  };
              }
            )
          ];
        };
      reader = {
        permissions.write = false;
      };
      readers = shared {
        writer.lifecycle.expireAfterDays = 7;
        reader-a = reader;
        reader-b = reader;
      };
      readerJob = jobEnv "reader-a-apps-bucket" (manifests readers);
    in
    (
      !evalFails readers
      && readerJob.LIFECYCLE_RULES.value == "null"
      && evalFails (shared {
        writer = { };
        reader = reader // {
          lifecycle.expireAfterDays = 7;
        };
      })
    )
    || throw "garage-bucket shared: ${builtins.toJSON readerJob}";

  # `maxSize` reaches the Job in bytes, and null by default. An instance that
  # only reads may not set it.
  garage-bucket-max-size =
    let
      maxSizeOf =
        config:
        (jobEnv "media-apps-bucket" (
          manifests (withBuckets {
            inherit config;
          })
        )).MAX_SIZE.value;
    in
    maxSizeOf { maxSize = "1Gi"; } == "1073741824"
    && maxSizeOf { } == "null"
    && evalFails (withBuckets {
      config = {
        maxSize = "1Gi";
        permissions.write = false;
      };
    });
}
