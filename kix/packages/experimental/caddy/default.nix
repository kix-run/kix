# caddy: the Caddy web server and reverse proxy, from the official image.
#
# Installs a ServiceAccount, a Deployment, a Service on ports 80 and 443
# (LoadBalancer by default), a HorizontalPodAutoscaler on CPU, and, when
# `customDomainsService.enabled`, a second LoadBalancer Service named
# `<instance>-custom-domains`.
#
# Dependencies:
#   caddyfile             a secret with the key `Caddyfile`. A
#                         `packages.secret` instance or a `packages.secret-ref`
#                         instance. Every key is a file in /etc/caddy, so
#                         snippets the Caddyfile imports can sit beside it.
#   storage (optional)    a claim for /data, where Caddy keeps certificates,
#                         OCSP staples, and ACME account keys. Defaults to an
#                         emptyDir.
#
# Minimal instance:
#
#   instances.edge = {
#     caddy.package = packages.experimental.caddy;
#     caddy-config = {
#       package = packages.secret;
#       aliases = [ "caddyfile" ];
#       config.keys = [ "Caddyfile" ];
#       config.source = ./secrets/caddyfile.sops.yaml;
#     };
#   };
#
# The Caddyfile must answer `/healthz` on port 8080, which both probes call.
# Port 2019 serves metrics when the Caddyfile moves the admin endpoint off
# localhost (`admin :2019`).
#
# A Kix-built `caddyfile` secret restarts the pods when it changes. A
# `secret-ref` secret has no content hash, so Caddy reads a changed
# Caddyfile on the next restart.
#
# Network: egress to anywhere, for the upstreams a Caddyfile can name and
# for ACME.
#
# `out`: the main Service's `name`, `fqdn`, and `port`, and `version`, the
# Caddy version `image.tag` names.
#
# Escape hatches: `image` for a build with plugins, and the instance's
# `partsOverlays`.
#
# Upgrades: Caddy 2.11.9 reads the certificates, the local CA, and the ACME
# account keys that 2.10.0 left in /data, and serves the same certificates
# without issuing new ones. The image's user, ports, environment, and
# default command are unchanged. Caddy 2.11 refuses some Caddyfiles that
# 2.10 accepted, such as two `expression` lines in one matcher set or an
# unknown TLS `protocol_min`. A refused Caddyfile stops the new pod at start,
# and the old pod keeps serving. To go back, run `kix rollback` or deploy
# the older package over the newer one. 2.10.0 starts on the /data that
# 2.11.9 wrote and serves the same certificates. Upstream says nothing about which versions upgrade
# directly to which, or about going back. Upstream publishes no range of
# supported Kubernetes versions, so the package sets no `meta.k8s`.
#
# Limits: without `storage`, each pod keeps its own certificates on an
# emptyDir, so a new pod requests them again and can reach the ACME issuer's
# rate limits. With several replicas, the issuer's HTTP or TLS check can
# reach a pod that did not ask for the certificate, and then fails, so give
# them a shared `storage` or use the DNS check. Several replicas share
# `storage` only when its claim is ReadWriteMany (`out.accessModes`). Any
# other claim mounts on one node, so Caddy then runs one replica
# (`availability.max = "none"` on the Deployment, with its reason), rolls out
# with `Recreate`, and gets no HorizontalPodAutoscaler; setting `replicas`
# above 1 fails the build.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  name = scope.instanceName;
  release = "2.11.9";

  # Stateless and serving user traffic: two replicas once a pod restart
  # must not be downtime, spread so either survives a lost node or zone.
  replicasForLevel = kix.availability.pick availability {
    none = 1;
    pod = 2;
    node = 2;
    zone = 2;
  };

  # The official image defines no user. uid 65532 is the conventional
  # unprivileged `nonroot` id.
  uid = 65532;
in
{
  meta = {
    version = release;
    description = "Caddy web server and reverse proxy";
    owner = "app-team";
    network = {
      # Entities for auto-derived external ingress (LoadBalancer Service).
      externalIngressEntities = [ "all" ];
      intents = {
        external = {
          egress = [
            {
              to = "world";
              entities = [ "all" ];
            }
          ];
        };
      };
    };
  };

  options = {
    image = kix.options.image {
      repository = "docker.io/library/caddy";
      tag = release;
      digest = "sha256:4851e54a46b206517c574821bb5cc67f170d2156041e9fbc4c9193b45e84a75b";
    };
    replicas = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = ''
        Number of Caddy `Deployment` replicas. When `null` (the default), Kix
        sets 1 replica if `storage` does not support `ReadWriteMany` (since pods
        on multiple nodes cannot mount the claim), and otherwise derives the
        count from the availability level.
      '';
    };
    resources = kix.options.resources {
      requests = {
        cpu = "200m";
        memory = "256Mi";
      };
      limits = {
        cpu = "500m";
        memory = "512Mi";
      };
    };

    service = lib.mkOption {
      type = lib.types.submodule {
        options = {
          type = lib.mkOption {
            type = lib.types.str;
            default = "LoadBalancer";
            description = "Service `spec.type` of the main Service.";
          };
          annotations = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            default = { };
            description = "Annotations on the main Service.";
          };
        };
      };
      default = { };
      description = "The Service that serves ports 80 and 443.";
    };

    customDomainsService = lib.mkOption {
      type = lib.types.submodule {
        options = {
          enabled = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Emit a second LoadBalancer Service, `<instance>-custom-domains`, on ports 80 and 443.";
          };
          annotations = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            default = { };
            description = "Annotations on the custom-domains Service.";
          };
        };
      };
      default = { };
      description = "An optional second LoadBalancer Service for custom domains.";
    };

    hpa = lib.mkOption {
      type = lib.types.submodule {
        options = {
          minReplicas = lib.mkOption {
            type = lib.types.nullOr lib.types.int;
            default = null;
            description = "HorizontalPodAutoscaler `spec.minReplicas`. When `null` (the default), it is the number of replicas the `Deployment` starts with, up to `hpa.maxReplicas`, so the autoscaler undoes neither `replicas` nor the availability level.";
          };
          maxReplicas = lib.mkOption {
            type = lib.types.nullOr lib.types.int;
            default = null;
            description = "HorizontalPodAutoscaler `spec.maxReplicas`. When `null` (the default), it is the number of replicas the declared zones can hold at availability `zone` (one per zone, unless `replicasPerDomain` allows more), and 10 otherwise, or `hpa.minReplicas` when that is higher.";
          };
          targetCPUUtilization = lib.mkOption {
            type = lib.types.int;
            default = 60;
            description = "Average CPU utilization, as a percentage of the CPU request, that the autoscaler targets.";
          };
        };
      };
      default = { };
      description = "HorizontalPodAutoscaler configuration for the Deployment. Omitted when `storage` does not support `ReadWriteMany`, because Caddy then runs a single replica.";
    };
  };

  build =
    {
      self,
      config,
      clusterConfig,
      caddyfile,
      storage ? null,
    }:
    let
      caddyfileSecret = kix.contracts.secret.helpers.use {
        inherit scope;
        arg = "caddyfile";
        dep = caddyfile;
        keys = [ "Caddyfile" ];
      };

      # A Kix-built Secret has a content hash. A changed Caddyfile then
      # rolls the pods, since Caddy reads it only at start.
      configAnnotations = lib.optionalAttrs (caddyfileSecret.out ? contentHash) {
        "checksum/caddyfile" = caddyfileSecret.out.contentHash;
      };

      # Pods on several nodes can mount the claim only when it is
      # ReadWriteMany. Any other claim limits Caddy to one pod.
      # `out.accessModes` lists them separated by spaces.
      singleWriter =
        storage != null
        && !(builtins.elem "ReadWriteMany" (
          lib.splitString " " (builtins.unsafeDiscardStringContext (storage.out.accessModes or ""))
        ));
      replicas =
        if config.replicas != null then
          config.replicas
        else if singleWriter then
          1
        else
          replicasForLevel;

      minReplicas =
        if config.hpa.minReplicas != null then
          config.hpa.minReplicas
        else if config.hpa.maxReplicas != null then
          lib.min replicas config.hpa.maxReplicas
        else
          replicas;

      zones = clusterConfig.cluster.capabilities.availabilityZones or null;
      zoneLimit = lib.findFirst (
        c: c.topologyKey == clusterConfig.cluster.topology.zoneKey && c.whenUnsatisfiable == "DoNotSchedule"
      ) null (self.deployment.rawManifest.spec.template.spec.topologySpreadConstraints or [ ]);
      # The zones hold no more pods than this. A higher `minReplicas` stays
      # the maximum too, so the build refuses it with the reason.
      maxReplicas =
        if config.hpa.maxReplicas != null then
          config.hpa.maxReplicas
        else if zoneLimit != null && builtins.isList zones then
          lib.max minReplicas (builtins.length zones * zoneLimit.maxSkew)
        else
          lib.max minReplicas 10;

      dataVolume =
        if storage != null then
          { name = "data"; } // (kix.mount.pvc storage { mountPath = "/data"; }).source
        else
          {
            name = "data";
            emptyDir = { };
          };
    in
    {
      serviceAccount = scope.mkResource {
        apiVersion = "v1";
        kind = "ServiceAccount";
        name = name;
      };

      deployment =
        {
          inherit name;
          spec = {
            inherit replicas;
            revisionHistoryLimit = 10;
            selector.matchLabels = scope.selectorLabels;
            template.metadata.annotations = configAnnotations;
            template.spec = {
              serviceAccountName = self.serviceAccount.out.name;
              automountServiceAccountToken = false;
              # Caddy's `grace_period` is unbounded by default, so the
              # Kubernetes default of 30s is what ends a drain.
              terminationGracePeriodSeconds = 30;
              securityContext = {
                # Caddy listens on 80 and 443 as a non-root user. The
                # official image sets the cap_net_bind_service file
                # capability on /usr/bin/caddy, but the kernel ignores file
                # capabilities when allowPrivilegeEscalation is false. The
                # pod lowers the privileged-port floor instead (a safe
                # sysctl since Kubernetes 1.22).
                sysctls = [
                  {
                    name = "net.ipv4.ip_unprivileged_port_start";
                    value = "0";
                  }
                ];
                # Makes a `storage` claim writable by the Caddy user.
                fsGroup = uid;
                fsGroupChangePolicy = "OnRootMismatch";
              };
              containers = [
                {
                  name = "caddy";
                  image = kix.image.ref config.image;
                  imagePullPolicy = config.image.pullPolicy;
                  args = [
                    "caddy"
                    "run"
                    "--config"
                    "/etc/caddy/Caddyfile"
                  ];
                  ports = [
                    (kix.port "health" 8080)
                    (kix.port "http" 80)
                    (kix.port "https" 443)
                    (kix.port "metrics" 2019)
                  ];
                  livenessProbe = {
                    httpGet = {
                      path = "/healthz";
                      port = 8080;
                    };
                    periodSeconds = 10;
                    failureThreshold = 3;
                    successThreshold = 1;
                    timeoutSeconds = 1;
                  };
                  readinessProbe = {
                    httpGet = {
                      path = "/healthz";
                      port = 8080;
                    };
                    periodSeconds = 10;
                    failureThreshold = 3;
                    successThreshold = 1;
                    timeoutSeconds = 1;
                  };
                  resources = config.resources;
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = uid;
                    runAsGroup = uid;
                    allowPrivilegeEscalation = false;
                    privileged = false;
                    readOnlyRootFilesystem = true;
                  };
                  volumeMounts = [
                    {
                      name = "caddy-config";
                      mountPath = "/etc/caddy";
                      readOnly = true;
                    }
                    # The official image sets XDG_DATA_HOME=/data (certificates,
                    # OCSP staples, locks) and XDG_CONFIG_HOME=/config (autosaved
                    # config).
                    {
                      name = "data";
                      mountPath = "/data";
                    }
                    {
                      name = "config";
                      mountPath = "/config";
                    }
                    # The root filesystem is read-only. Caddy and its plugins
                    # write temporary files, such as large request bodies, to
                    # os.TempDir(), which is /tmp.
                    {
                      name = "tmp";
                      mountPath = "/tmp";
                    }
                  ];
                }
              ];
              volumes = [
                {
                  name = "caddy-config";
                  secret = {
                    secretName = caddyfileSecret.out.name;
                    defaultMode = 420;
                  };
                }
                dataVolume
                {
                  name = "config";
                  emptyDir = { };
                }
                {
                  name = "tmp";
                  emptyDir = { };
                }
              ];
            };
          }
          # A claim that mounts on one node holds the new pod off until the
          # old one lets go of it, so the rollout stops the old pod first.
          // lib.optionalAttrs singleWriter {
            strategy.type = "Recreate";
          }
          # Below `node`, a surge pod keeps a single replica serving through
          # a rollout. At `node` and `zone` each node or zone holds one
          # replica, so a surge pod would have nowhere to run, and Kix's
          # default strategy replaces one pod at a time.
          // lib.optionalAttrs (!singleWriter && !kix.availability.atLeast "node" availability) {
            strategy = {
              type = "RollingUpdate";
              rollingUpdate = {
                maxSurge = 1;
                maxUnavailable = 0;
              };
            };
          };
        }
        // lib.optionalAttrs singleWriter {
          availability = {
            max = "none";
            reason = "The `storage` claim is not ReadWriteMany, so only pods on one node can mount /data.";
          };
        }
        |> scope.mkDeployment;

      service =
        self.deployment
        |> kix.service.fromWorkload {
          inherit name;
          type = config.service.type;
          annotations = config.service.annotations;
          ports = [
            {
              name = "http";
              port = 80;
              targetPort = 80;
              protocol = "TCP";
            }
            {
              name = "https";
              port = 443;
              targetPort = 443;
              protocol = "TCP";
            }
          ];
        }
        |> scope.mkResource;

      customDomainsService =
        if config.customDomainsService.enabled then
          self.deployment
          |> kix.service.fromWorkload {
            name = "${name}-custom-domains";
            type = "LoadBalancer";
            annotations = config.customDomainsService.annotations;
            ports = [
              {
                name = "http";
                port = 80;
                targetPort = 80;
                protocol = "TCP";
              }
              {
                name = "https";
                port = 443;
                targetPort = 443;
                protocol = "TCP";
              }
            ];
          }
          |> scope.mkResource
        else
          null;

      # One replica on a claim that mounts on one node leaves the
      # autoscaler nothing to add.
      hpa =
        if singleWriter then
          null
        else
          scope.mkResource {
            apiVersion = "autoscaling/v2";
            kind = "HorizontalPodAutoscaler";
            inherit name;
            spec = {
              scaleTargetRef = {
                apiVersion = "apps/v1";
                kind = "Deployment";
                name = self.deployment.out.name;
              };
              inherit minReplicas maxReplicas;
              metrics = [
                {
                  type = "Resource";
                  resource = {
                    name = "cpu";
                    target = {
                      type = "Utilization";
                      averageUtilization = config.hpa.targetCPUUtilization;
                    };
                  };
                }
              ];
            };
          };

      # No PodDisruptionBudget here: the availability plugin derives one for
      # every workload above a single replica, and an explicit
      # minAvailable = 1 blocked eviction outright on a single-replica
      # cluster.
      root = {
        resource = self.service;
        out.version = kix.image.version config.image;
      };
    };
}
