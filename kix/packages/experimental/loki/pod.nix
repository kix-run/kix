# What the loki and loki-microservices packages build alike: the pods that
# run Loki, and the objects those pods mount. ../loki/default.nix holds the
# documentation.
{
  scope,
  lib,
  kix,
}:
let
  name = scope.instanceName;
  httpPort = 3100;
  dataPath = "/var/loki";
  configDir = "/etc/loki";
  runtimeDir = "/etc/loki-runtime";
  rulesDir = "/etc/loki-rules";
  securityContext = {
    allowPrivilegeEscalation = false;
    readOnlyRootFilesystem = true;
    capabilities.drop = [ "ALL" ];
  };
in
{
  inherit
    httpPort
    dataPath
    runtimeDir
    rulesDir
    securityContext
    ;

  # Return the shared parts of one instance, and `workload`, which adds a
  # Loki pod to the arguments of a workload.
  forInstance =
    {
      self,
      config,
      clusterConfig,
      storageClasses,
      priorityClass,
      # From config.nix.
      ownedFlags,
      # What renderConfig returned: `bucket`, `merged`, `runtime`,
      # `ruleFiles`, and `flags`.
      rendered,
      # The labels of the pods that reach the bucket.
      storeSelector,
    }:
    let
      inherit (rendered) bucket merged;
      onBucket = bucket != null;
      credentials = if onBucket then bucket.out.credentials else null;
      guardRuntime = kix.healthCheck.runtimes.python;
      multiTenantQueries = merged.querier.multi_tenant_queries_enabled or false;
      storageClassName = kix.storage.classNameFor config.storage.storageClassName storageClasses;
      hasFilesystemPeriod = builtins.any (p: (p.object_store or null) == "filesystem") (
        merged.schema_config.configs or [ ]
      );
      # The volume that `claimTemplate` declares.
      claimMount = {
        name = "data";
        mountPath = dataPath;
      };

      bucketGuard = {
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
            TENANTS_ENABLED = lib.boolToString config.tenants.enabled;
            TENANTS_FILE = "${dataPath}/tenants-enabled";
          }
          // lib.optionalAttrs (!hasFilesystemPeriod) { NO_FILESYSTEM_PERIOD = "1"; }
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
      };

      # Loki parses flags with Go's flag package (pkg/util/cfg/flag.go
      # upstream).
      argsOf =
        target: extra:
        kix.mergeArgs {
          inherit scope;
          parser = "go";
          args = [
            target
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
            inherit onBucket;
            overridesOn = config.tenants.overrides != { };
          }
          ++ rendered.flags
          ++ extra;
        } config.extraArgs;

      envOf =
        inRing:
        kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            owned =
              lib.optional inRing {
                vars.POD_IP.valueFrom.fieldRef.fieldPath = "status.podIP";
                from = "the pod's IP, which Loki registers in its rings (common.instance_addr)";
              }
              ++ lib.optionals onBucket [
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
    in
    {
      inherit hasFilesystemPeriod;

      claimTemplate = size: {
        metadata.name = "data";
        spec = {
          accessModes = [ "ReadWriteOnce" ];
          resources.requests.storage = toString size;
        }
        // lib.optionalAttrs (storageClassName != null) { inherit storageClassName; };
      };

      # Add the pod of one Loki container to `workload`, the arguments of
      # scope.mkDeployment or scope.mkStatefulSet.
      workload =
        {
          workload,
          # The name of the container.
          container,
          podLabels,
          # The entry of `kix.mergeArgs` that owns Loki's `-target`, and
          # entries for more flags.
          target,
          args ? [ ],
          ports,
          resources,
          gracePeriod,
          # The mount of `dataPath`, or null for the volume of `claimTemplate`.
          dataMount,
          inRing ? true,
          # Whether the pod runs the bucket guard, and mounts the rule files.
          guard ? false,
          rules ? false,
        }:
        let
          volumeMounts = if dataMount == null then "volumeMounts" else null;
          data = lib.optional (dataMount != null) dataMount;
        in
        workload
        // {
          spec = workload.spec // {
            template = {
              metadata.labels = podLabels;
              metadata.annotations = kix.checksums {
                config = self.configMap;
                bucket-guard = if guard then self.guardScript else null;
                s3-credentials = credentials;
              };
              spec = {
                serviceAccount = self.serviceAccount;
                automountServiceAccountToken = false;
                ${if priorityClass != null then "priorityClassName" else null} = priorityClass.out.name;
                terminationGracePeriodSeconds = gracePeriod;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = 10001;
                  runAsGroup = 10001;
                  fsGroup = 10001;
                  fsGroupChangePolicy = "OnRootMismatch";
                  seccompProfile.type = "RuntimeDefault";
                };
                ${if guard then "initContainers" else null} = [
                  (bucketGuard // { ${volumeMounts} = [ claimMount ]; })
                ];
                containers = [
                  {
                    name = container;
                    image = kix.image.ref config.image;
                    imagePullPolicy = config.image.pullPolicy;
                    args = argsOf target args;
                    env = envOf inRing;
                    inherit ports resources securityContext;
                    readinessProbe = {
                      httpGet = {
                        path = "/ready";
                        port = "http";
                      };
                      initialDelaySeconds = 15;
                      periodSeconds = 10;
                    };
                    # /ready answers 503 while the write-ahead log replays
                    # after a restart, which can take minutes, so liveness
                    # only asks whether the port is open.
                    livenessProbe = {
                      tcpSocket.port = "http";
                      periodSeconds = 20;
                      failureThreshold = 6;
                    };
                    ${volumeMounts} = [ claimMount ];
                  }
                ];
              };
            };
          };
        }
        |> kix.withMountsOn container (
          data
          ++ [
            self.configMount
            self.tmpMount
          ]
          ++ lib.optional (self.runtimeMount != null) self.runtimeMount
          ++ lib.optionals rules self.rulesMounts
        )
        |> (if guard then kix.withMountsOn "bucket-guard" (data ++ [ self.guardScriptMount ]) else lib.id);

      # What the `loki` contract publishes. One address takes pushes and
      # queries.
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

      parts = {
        configMap = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-config";
          data."config.yaml" = builtins.toJSON merged;
        };
        configMount = kix.mount.configMap self.configMap {
          name = "config";
          mountPath = configDir;
          readOnly = true;
        };

        # Loki rereads this file every `runtime_config.period` (10s), and the
        # kubelet updates a mounted ConfigMap in place, so a change to the
        # overrides needs no restart and the pod template carries no
        # checksum of it.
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

        # One ConfigMap of rule files per tenant, mounted as that tenant's
        # directory. The ruler rereads them every `ruler.poll_interval`, so
        # they carry no checksum either. The keys carry a prefix, because
        # the library drops a part named `root` or `meta`.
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
        ) rendered.ruleFiles;
        rulesMounts = lib.mapAttrsToList (
          tenant: _:
          kix.mount.configMap self.rulesConfigMaps."rules-${tenant}" {
            name = "rules-${tenant}";
            mountPath = "${rulesDir}/${tenant}";
            readOnly = true;
          }
        ) rendered.ruleFiles;

        tmpMount = kix.mount.emptyDir {
          name = "tmp";
          mountPath = "/tmp";
          sizeLimit = "256Mi";
        };

        guardScript =
          if onBucket then
            scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "${name}-bucket-guard";
              data."bucket-guard.py" = builtins.readFile ./bucket-guard.py;
            }
          else
            null;
        guardScriptMount =
          if onBucket then
            kix.mount.configMap self.guardScript {
              name = "bucket-guard";
              mountPath = "/bucket-guard";
              readOnly = true;
            }
          else
            null;

        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
          extra.automountServiceAccountToken = false;
        };

        storeEgress =
          if !onBucket then
            null
          else
            kix.operandPolicy {
              inherit scope;
              name = "${name}-object-storage";
              operandOf = null;
              selector = storeSelector;
              outside = kix.contracts.s3Bucket.helpers.outside {
                inherit scope;
                inherit (clusterConfig) clusterDomain;
                dep = bucket;
              };
            };
      };
    };
}
