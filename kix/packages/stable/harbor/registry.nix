# Harbor registry (OCI blob storage), with the registryctl sidecar and, when
# metrics are on, the nginx that serves the registry's metrics.

{ availability }:
{
  self,
  config,
  clusterConfig,
  scope,
  lib,
  kix,
  redis,
  storage ? null,
  s3Bucket ? null,
  harborSecrets,
  caBundle ? null,
  prometheus ? null,
  reloader ? null,
  ...
}:

let
  c = import ./common.nix { inherit lib kix scope; };
  inherit (c)
    name
    metricsPort
    registryDebugPort
    registryUser
    svc
    ;
  b = c.forBuild {
    inherit
      self
      config
      redis
      harborSecrets
      caBundle
      prometheus
      reloader
      ;
  };
  inherit (b)
    metricsEnabled
    secrets
    ca
    redisServer
    valkeySecret
    checksumOf
    reloadOn
    redisAuth
    redisSentinel
    redisTls
    redisAddr
    redisPasswordRef
    valkeyChecksum
    caTrust
    componentSelector
    componentLabels
    containerSecurityContext
    caBundleMount
    tmpMount
    harborPodDefaults
    registryProbe
    registryCtlProbe
    registryMetricsProbe
    metricsContainerPort
    metricsServicePort
    ;

  bucket = if s3Bucket == null then null else s3Bucket.out;
  onBucket = bucket != null;
  bucketEndpoint = if onBucket then kix.endpoints.parseUrl bucket.url else null;
  instanceOf = dep: "${dep._meta.namespaceName or "?"}/${dep._meta.instanceName or "?"}";

  # The registry keeps blobs in one place: the bucket when there is one,
  # else the claim. It does not copy blobs from the claim to a bucket.
  _blobStore =
    if onBucket && storage != null then
      scope.fail {
        dependency = "storage";
        message = "This instance has deps.s3Bucket (${instanceOf s3Bucket}) and deps.storage (${instanceOf storage}). With a bucket, the registry would keep every image layer in the bucket and would not read the claim, so the images already on the claim would no longer pull.";
        fix = "To keep the images on the claim, stop the bucket ${instanceOf s3Bucket} from binding as s3Bucket: remove any deps.s3Bucket line, and set aliases = [ ] on ${instanceOf s3Bucket}${
          lib.optionalString (
            (s3Bucket._meta.instanceName or null) == "s3Bucket"
          ) " and give it a name other than s3Bucket"
        }. To start empty on the bucket, remove the claim instance ${instanceOf storage} and any deps.storage line that names it; a deploy with --prune then deletes the claim and, unless its volume's reclaim policy is Retain, the images on it. To move the images to the bucket, deploy a second Harbor on the bucket and copy them to it with Harbor's replication.";
      }
    else if !onBucket && storage == null then
      scope.fail {
        dependency = "storage";
        message = "This instance has no deps.storage and no deps.s3Bucket, so the registry has nowhere to keep image layers.";
        fix = "Add a persistent-volume-claim instance with a size in this namespace, which binds as storage by default, or connect deps.s3Bucket to a bucket.";
      }
    else
      null;

  replicas =
    if config.registry.replicas == null then
      if onBucket then
        kix.availability.pick availability {
          none = 1;
          pod = 2;
          node = 2;
          zone = 2;
        }
      else
        1
    else if !onBucket && storage != null && config.registry.replicas > 1 then
      scope.fail {
        option = "registry.replicas";
        message = "registry.replicas is ${toString config.registry.replicas}, but this instance keeps image layers on the claim ${instanceOf storage} (deps.storage), and the package runs one registry pod on a claim.";
        fix = "Set registry.replicas to null or 1. Several registry pods need a bucket: on a new Harbor, connect deps.s3Bucket in place of the claim. To keep the images on this claim, deploy a second Harbor on a bucket and copy them to it with Harbor's replication.";
      }
    else
      config.registry.replicas;

  driver = if onBucket then "s3" else "filesystem";
  registryStorageKeys = [
    "cache"
    "maintenance"
    "delete"
    "redirect"
    driver
  ];
  # A non-attrset `storage` is left to mergeGuarded, which refuses it
  # as the replaced ancestor of the locked driver keys.
  storageSettings = config.registry.settings.storage or { };
  badStorageKeys = lib.optionals (builtins.isAttrs storageSettings) (
    builtins.filter (k: !(builtins.elem k registryStorageKeys)) (
      builtins.attrNames (lib.filterAttrs (_: v: v != null) storageSettings)
    )
  );
  # The bucket's address and name come from deps.s3Bucket, and the key
  # arrives as REGISTRY_STORAGE_S3_ACCESSKEY and _SECRETKEY, which
  # distribution reads over the file. With a regionendpoint, distribution
  # always uses path-style addresses (<url>/<bucket>) and has no setting for
  # the other style, so the bucket's `pathStyle` is not read here.
  # `out.bucketEndpoint` (default.nix) relies on this.
  driverLocked =
    if onBucket then
      map
        (k: [
          "storage"
          "s3"
          k
        ])
        [
          "accesskey"
          "secretkey"
          "bucket"
          "region"
          "regionendpoint"
          "secure"
        ]
    else
      [
        [
          "storage"
          "filesystem"
        ]
      ];
  driverSettings =
    if onBucket then
      {
        s3 = {
          inherit (bucket) bucket region;
          regionendpoint = bucket.url;
          secure = bucketEndpoint.scheme == "https";
        };
        # Clients fetch layers through Harbor. With redirects on, the
        # registry sends each client to a signed URL on the bucket's own
        # address instead (see the package header).
        redirect.disable = true;
      }
    else
      {
        filesystem.rootdirectory = "/storage";
        redirect.disable = false;
      };
  registryConfig =
    if badStorageKeys != [ ] then
      scope.fail {
        option = "registry.settings.storage";
        message = "registry.settings.storage sets ${lib.concatStringsSep " and " badStorageKeys}, which Harbor's registry (distribution 2.8) reads as a second storage driver beside ${driver}, so it would not start.";
        fix =
          "Remove ${lib.concatStringsSep " and " badStorageKeys} from registry.settings.storage."
          +
            lib.optionalString (!onBucket && builtins.elem "s3" badStorageKeys)
              " To store image layers in a bucket on a new Harbor, connect deps.s3Bucket in place of the claim. To keep the images on this claim, deploy a second Harbor on a bucket and copy them to it with Harbor's replication.";
      }
    else
      builtins.seq _blobStore lib.filterAttrsRecursive (_: v: v != null) (
        kix.mergeGuarded
          {
            inherit scope;
            option = "registry.settings";
            locked = driverLocked ++ [
              [
                "redis"
                "addr"
              ]
              [
                "redis"
                "db"
              ]
              [
                "redis"
                "sentinelMasterSet"
              ]
              [
                "redis"
                "password"
              ]
              [
                "http"
                "addr"
              ]
              [
                "http"
                "debug"
              ]
              [ "auth" ]
            ];
          }
          {
            version = "0.1";
            log = {
              level = "info";
              fields.service = "registry";
            };
            storage = driverSettings // {
              cache.layerinfo = "redis";
              maintenance.uploadpurging = {
                enabled = true;
                age = "168h";
                interval = "24h";
                dryrun = false;
              };
              delete.enabled = true;
            };
            # The password arrives as REGISTRY_REDIS_PASSWORD;
            # distribution reads REGISTRY_* env over the file.
            redis = {
              addr = redisAddr;
              # Null leaves the key out of the file.
              enableTLS = if redisTls then true else null;
              db = 2;
              readtimeout = "10s";
              writetimeout = "10s";
              dialtimeout = "10s";
              pool = {
                maxidle = 100;
                maxactive = 500;
                idletimeout = "60s";
              };
            }
            // lib.optionalAttrs redisSentinel { sentinelMasterSet = redisServer.out.sentinel.primarySet; };
            # Distribution serves its metrics on the debug listener only.
            # That listener has no login and is not meant for other pods, so
            # it must stay on loopback. nginx in the `metrics` container
            # passes on /metrics alone. Without `debug`, there is no
            # listener.
            http = {
              addr = ":5000";
              relativeurls = false;
            }
            // lib.optionalAttrs metricsEnabled {
              debug = {
                addr = "127.0.0.1:${toString registryDebugPort}";
                prometheus = {
                  enabled = true;
                  path = "/metrics";
                };
              };
            };
            auth.htpasswd = {
              realm = "harbor-registry-basic-realm";
              path = "/etc/registry-auth/passwd";
            };
            validation.disabled = true;
            compatibility.schema1.enabled = true;
          }
          config.registry.settings
      );
  # With redirects on, the registry answers a layer request with a signed
  # URL on the bucket's address, and core and jobservice follow it too
  # when they read a manifest or a layer through the registry.
  redirectOn = onBucket && !(registryConfig.storage.redirect.disable or false);
  storeReaders = [
    "registry"
  ]
  ++ lib.optionals redirectOn [
    "core"
    "jobservice"
  ];

  # Each part gets a rule to the world only for what it calls there:
  # - core: OIDC sign-in and proxy-cache pulls, on 443.
  # - jobservice: replication and webhooks, on 443.
  # - registry: 443 only when registry.settings sets `notifications` or
  #   `proxy`, the two settings that make it call outside. Its storage
  #   accepts no driver but the one the package sets, so no other driver
  #   can call outside. Anything else goes through a platform intent (see
  #   the package header).
  # - portal and exporter: nothing. They talk only to other Harbor parts.
  # Every part that reads a bucket outside the cluster also gets the
  # bucket's port. A bucket inside the cluster gets the policy Kix derives
  # from the edge its `out.url` carries; the helper refuses one with no edge.
  # Redirects to a host inside the cluster are refused: clients outside it
  # cannot reach that host.
  internetParts = [
    "core"
    "jobservice"
  ]
  ++ lib.optional (builtins.any (k: (config.registry.settings.${k} or null) != null) [
    "notifications"
    "proxy"
  ]) "registry";
  storePort =
    if !onBucket then
      null
    else if
      redirectOn && kix.endpoints.isClusterHost clusterConfig.clusterDomain bucketEndpoint.host
    then
      scope.fail {
        option = "registry.settings.storage.redirect";
        message = "registry.settings.storage.redirect turns redirects on, so the registry answers each layer request with a URL on the bucket's address. deps.s3Bucket has url \"${bucket.url}\", a host inside the cluster, which clients outside the cluster and the nodes that pull images cannot reach.";
        fix = "Remove redirect from registry.settings.storage, so that pulls go through Harbor, or, on a kix.mkImport bucket, set out.url to an address of the same store that the clients can reach.";
      }
    else
      kix.contracts.s3Bucket.helpers.worldPort {
        inherit scope;
        inherit (clusterConfig) clusterDomain;
        dep = s3Bucket;
      };
  outsideEgress =
    component:
    let
      ports = lib.unique (
        lib.optional (builtins.elem component internetParts) 443
        ++ lib.optional (builtins.elem component storeReaders && storePort != null) storePort
      );
    in
    if ports == [ ] then
      null
    else
      kix.operandPolicy {
        inherit scope;
        name = "${name}-${component}-outside";
        operandOf = null;
        selector = componentSelector component;
        egress =
          (scope.networkPolicyEnforcer.netpol.translateIntentRules {
            intents.outside.egress = [
              {
                to = "world";
                ports = map (port: {
                  inherit port;
                  protocol = "TCP";
                }) ports;
              }
            ];
          }).egressRules;
      };
in
{
  registryOutside = outsideEgress "registry";
  coreOutside = outsideEgress "core";
  jobserviceOutside = outsideEgress "jobservice";

  registryConfigMap = scope.mkResource {
    apiVersion = "v1";
    kind = "ConfigMap";
    name = "${name}-registry";
    data = {
      # JSON is YAML, and distribution reads it as such.
      "config.yml" = builtins.toJSON registryConfig;
      "ctl-config.yml" = ''
        ---
        protocol: "http"
        port: 8080
        log_level: info
        registry_config: "/etc/registry/config.yml"
      '';
    }
    // lib.optionalAttrs metricsEnabled {
      # The exact match and the path on proxy_pass send the registry nothing
      # but /metrics, however the request spells its path.
      "metrics-nginx.conf" = ''
        worker_processes 1;
        pid /tmp/nginx.pid;
        error_log /dev/stderr warn;
        events {
            worker_connections 64;
        }
        http {
            access_log off;
            client_body_temp_path /tmp/client_body_temp;
            proxy_temp_path /tmp/proxy_temp;
            fastcgi_temp_path /tmp/fastcgi_temp;
            uwsgi_temp_path /tmp/uwsgi_temp;
            scgi_temp_path /tmp/scgi_temp;
            server {
                listen ${toString metricsPort};
                listen [::]:${toString metricsPort};
                location = /metrics {
                    limit_except GET {
                        deny all;
                    }
                    proxy_pass http://127.0.0.1:${toString registryDebugPort}/metrics;
                }
                location = /healthz {
                    return 200;
                }
                location / {
                    return 404;
                }
            }
        }
      '';
    };
  };

  registryService =
    self.registryDeployment
    |> kix.service.fromWorkload {
      name = svc.registry;
      labels = componentLabels "registry";
      ports = [
        {
          name = "http-registry";
          port = 5000;
          targetPort = 5000;
          protocol = "TCP";
        }
        {
          name = "http-controller";
          port = 8080;
          targetPort = 8080;
          protocol = "TCP";
        }
      ]
      ++ metricsServicePort;
      outputs.port = "5000";
    }
    |> scope.mkResource;

  registryDeployment =
    let
      configMount = kix.mount.configMap self.registryConfigMap {
        name = "registry-config";
        mountPath = "/etc/registry/config.yml";
        subPath = "config.yml";
      };
      ctlConfigMount = kix.mount.configMap self.registryConfigMap {
        name = "registry-config";
        mountPath = "/etc/registryctl/config.yml";
        subPath = "ctl-config.yml";
      };
      metricsConfigMount = kix.mount.configMap self.registryConfigMap {
        name = "registry-config";
        mountPath = "/etc/nginx/nginx.conf";
        subPath = "metrics-nginx.conf";
      };
      dataMounts = lib.optional (!onBucket) (
        kix.mount.pvc storage {
          name = "registry-data";
          mountPath = "/storage";
        }
      );
      credentials = if onBucket then bucket.credentials else null;
      authMount = kix.mount.emptyDir {
        name = "registry-auth";
        mountPath = "/etc/registry-auth";
        sizeLimit = "1Mi";
      };
      registryEnv =
        secrets.out.mkEnv { REGISTRY_HTTP_SECRET = "registryHttpSecret"; }
        ++ lib.optional redisAuth (redisPasswordRef "REGISTRY_REDIS_PASSWORD")
        ++ lib.optionals onBucket (
          kix.mkEnvVars {
            REGISTRY_STORAGE_S3_ACCESSKEY = credentials.out.keyRef "accessKeyId";
            REGISTRY_STORAGE_S3_SECRETKEY = credentials.out.keyRef "secretAccessKey";
          }
        )
        ++ kix.mkEnvVars caTrust;
    in
    {
      name = "${name}-registry";
      labels = componentSelector "registry";
    }
    // lib.optionalAttrs (!onBucket) {
      availability = {
        max = "none";
        reason = "Without deps.s3Bucket, this package stores Harbor registry blobs and upload state on a single PersistentVolumeClaim (`storage`) using the filesystem driver, so pods across nodes cannot share storage.";
      };
    }
    // {
      spec = {
        inherit replicas;
        revisionHistoryLimit = 5;
        # Two pods on one claim cannot run at once; pods on a bucket can.
        strategy.type = if onBucket then "RollingUpdate" else "Recreate";
        selector.matchLabels = componentSelector "registry";
        template.metadata.annotations = {
          "checksum/config" = self.registryConfigMap.out.contentHash;
        }
        // checksumOf "harbor-secrets" secrets
        // checksumOf "ca-bundle" ca
        // valkeyChecksum
        // checksumOf "s3-credentials" credentials;
        template.spec = harborPodDefaults // {
          securityContext = harborPodDefaults.securityContext // {
            fsGroupChangePolicy = "OnRootMismatch";
          };
          # The registry checks core's and jobservice's basic auth
          # against a bcrypt htpasswd line. Nix has no bcrypt, and a
          # SOPS value is not readable at evaluation, so this
          # container computes the line from registryPassword when the
          # pod starts. `-i` reads the password from stdin, which keeps
          # it out of the process arguments.
          initContainers = [
            {
              name = "htpasswd";
              image = kix.image.ref config.htpasswd.image;
              imagePullPolicy = config.htpasswd.image.pullPolicy;
              command = [
                "/bin/sh"
                "-c"
                ''printf '%s' "$REGISTRY_PASSWORD" | htpasswd -niB ${registryUser} > /etc/registry-auth/passwd''
              ];
              env = secrets.out.mkEnv { REGISTRY_PASSWORD = "registryPassword"; };
              resources = {
                requests = {
                  cpu = "10m";
                  memory = "16Mi";
                };
                limits = {
                  cpu = "100m";
                  memory = "64Mi";
                };
              };
              securityContext = containerSecurityContext;
            }
          ];
          containers = [
            {
              name = "registry";
              image = kix.image.ref config.registry.image;
              command = [ "/usr/bin/registry_DO_NOT_USE_GC" ];
              args = [
                "serve"
                "/etc/registry/config.yml"
              ];
              imagePullPolicy = config.registry.image.pullPolicy;
              ports = [ (kix.port "registry" 5000) ];
              livenessProbe = registryProbe // {
                initialDelaySeconds = 300;
              };
              readinessProbe = registryProbe // {
                initialDelaySeconds = 1;
              };
              env = registryEnv;
              resources = config.registry.resources;
              securityContext = containerSecurityContext;
            }
            {
              name = "registryctl";
              image = kix.image.ref config.registryctl.image;
              command = [ "/home/harbor/harbor_registryctl" ];
              args = [
                "-c"
                "/etc/registryctl/config.yml"
              ];
              imagePullPolicy = config.registryctl.image.pullPolicy;
              ports = [ (kix.port "registryctl" 8080) ];
              livenessProbe = registryCtlProbe // {
                initialDelaySeconds = 300;
              };
              readinessProbe = registryCtlProbe // {
                initialDelaySeconds = 1;
              };
              env =
                registryEnv
                ++ secrets.out.mkEnv {
                  CORE_SECRET = "coreSecret";
                  JOBSERVICE_SECRET = "jobserviceSecret";
                };
              resources = config.registryctl.resources;
              securityContext = containerSecurityContext;
            }
          ]
          ++ lib.optional metricsEnabled {
            name = "metrics";
            image = kix.image.ref config.portal.image;
            imagePullPolicy = config.portal.image.pullPolicy;
            ports = metricsContainerPort;
            livenessProbe = registryMetricsProbe;
            readinessProbe = registryMetricsProbe;
            resources = config.registryMetrics.resources;
            securityContext = containerSecurityContext;
          };
        };
      };
    }
    # Each call appends to the named containers' volumeMounts, so the order
    # of the calls is the order of the mounts in each container. Changing
    # it restarts the pod.
    |> kix.withMountsOn [ "registry" "registryctl" ] [ configMount ]
    |> kix.withMountsOn "registryctl" [ ctlConfigMount ]
    |> kix.withMountsOn [ "htpasswd" "registry" ] [ authMount ]
    |> kix.withMountsOn [ "registry" "registryctl" ] dataMounts
    |> kix.withMountsOn "registry" [
      (tmpMount "registry-tmp")
      caBundleMount
    ]
    |> kix.withMountsOn "registryctl" [
      caBundleMount
      (tmpMount "registryctl-tmp")
    ]
    |> (
      if metricsEnabled then
        kix.withMountsOn "metrics" [
          metricsConfigMount
          (tmpMount "registry-metrics-tmp")
        ]
      else
        lib.id
    )
    |> reloadOn [
      secrets
      ca
      valkeySecret
      credentials
    ]
    |> scope.mkDeployment;
}
