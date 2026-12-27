# kube-state-metrics: the exporter that turns the state of Kubernetes
# objects (pods, deployments, nodes, and more) into metrics.
#
# Installs a Deployment, its ServiceAccount, a ClusterRole that can list and
# watch the kinds it reports, and a Service on port 8080 (metrics) and 8081
# (its own telemetry). With a `prometheus` dependency and `metrics.enabled`,
# it also renders a ServiceMonitor through `kix.monitor`.
#
# Dependencies:
#   prometheus (optional)   the scraper whose ServiceMonitor builder it uses
#
# Minimal instance:
#
#   instances.monitoring.kube-state-metrics.package = packages.kube-state-metrics;
#
# `out`: the Service's `name`, `fqdn`, and `port`, and `version`, the
# kube-state-metrics version `image.tag` names. The Service name is the
# `job` label of every series, which the kube-state-metrics rules of
# prometheus-default-rules read through its `kubeStateMetrics` dependency.
# `customResourceMetrics` names the ConfigMap the pod mounts and the
# ServiceAccount it runs as, for the library plugin described next.
#
# Custom resources: the library plugin `custom-resource-metrics` writes a
# ConfigMap named `<instance>-custom-resources` and a ClusterRole for the
# kinds of custom resource in the build that declare a ready condition. The
# series `kix_custom_resource_ready` is 1 for each one that is ready and 0
# for each one that is not. kube-state-metrics reads the file again when the
# ConfigMap changes, without a pod restart, and its metrics are missing for
# a few seconds while it does. It logs a kind whose
# CustomResourceDefinition is missing and still serves everything else.
# `customResources` adds your own metrics to that file, and the access to
# read their kinds. To
# drop the series, pass `--metric-denylist=kix_custom_resource_ready` in
# `extraArgs`. A `--custom-resource-state-config` or
# `--custom-resource-state-config-file` there replaces the file.
#
# Memory: with that file, kube-state-metrics keeps every
# CustomResourceDefinition of the cluster in memory, about 55 MiB for 130 of
# them. 5000 custom resources add a few MiB. Set `resources` to change the
# request and the limit.
#
# Escape hatches: `extraArgs` for kube-state-metrics flags, and the
# instance's `partsOverlays`.
#
# Upgrades: kube-state-metrics keeps no data, so any version replaces any
# other, and going back is deploying the older package. From 2.21, the
# admission webhook and admission policy metrics have no `namespace` label,
# the init container resource metrics have no `node` label, and only
# `kube_serviceaccount_info` has `uid`. Queries that read those labels join
# on the matching `_info` metric instead. 2.21 also exits at start on flag
# values it accepted before, such as a malformed allowlist in `extraArgs`.
#
# Kubernetes versions: when the cluster sets `k8sVersion`, the package
# leaves out the collectors whose API that version does not serve, and
# their kinds from the ClusterRole. Those are the MutatingAdmissionPolicy
# collectors before 1.36. `--resources` in `extraArgs` replaces that choice.
#
# Limits: one replica at every availability level (`availability.max =
# "none"` on the Deployment), because a second unsharded replica duplicates
# every series. The package ships no alerts; prometheus-default-rules does.

{
  scope,
  lib,
  kix,
}:
let
  release = "v2.21.0";
  name = scope.instanceName;
  metricsPort = 8080;
  telemetryPort = 8081;
  customResourceConfig = {
    configMapName = "${name}-custom-resources";
    configKey = "config.yaml";
  };
  customResourceConfigDir = "/etc/customresourcestate";
in
{
  meta = {
    version = release;
    description = "kube-state-metrics: Kubernetes object state exporter";
    owner = "platform";
    defaultAliases = [ "kubeStateMetrics" ];
    # Upstream states support for the Kubernetes version of the client-go
    # it builds with (README "Kubernetes Version" and data.yaml). On an
    # older cluster the package leaves out the collectors whose API that
    # cluster does not serve (`collectorsSince`), so nothing is known to
    # fail from 1.25. Move `supported` with `release`.
    k8s = {
      minVersion = "1.25";
      supported = {
        minVersion = "1.37";
        maxVersion = "1.37";
        source = "the compatibility matrix in kube-state-metrics' README";
      };
    };
  };

  options = {
    image = kix.options.image {
      repository = "registry.k8s.io/kube-state-metrics/kube-state-metrics";
      tag = release;
      digest = "sha256:f087de8d12aa88c73469aaec9e72371c299bab95ee662144ba7a31ce848b0b47";
    };
    resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "128Mi";
      };
      limits = {
        cpu = "1";
        memory = "256Mi";
      };
    };
    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "--metric-labels-allowlist=pods=[app.kubernetes.io/name]" ];
      description = "kube-state-metrics flags appended after the package's, such as `--resources` or `--metric-labels-allowlist`. `--port`, `--telemetry-port`, and the sharding flags are refused: the probes and the Service use the ports, and the package runs one unsharded replica.";
    };
    customResources = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            kind = lib.mkOption {
              type = lib.types.str;
              example = "Certificate";
              description = "Kind of the custom resource.";
            };
            version = lib.mkOption {
              type = lib.types.str;
              example = "v1";
              description = "API version to read, without the group. The CustomResourceDefinition must serve it.";
            };
            metricNamePrefix = lib.mkOption {
              type = lib.types.str;
              default = "kube_customresource";
              description = "Prefix of each metric's name. Kix joins the two with an underscore. An empty string adds none.";
            };
            commonLabels = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
              description = "Labels with a fixed value for every metric of this kind.";
            };
            labelsFromPath = lib.mkOption {
              type = lib.types.attrsOf (lib.types.listOf lib.types.str);
              default = { };
              example = {
                name = [
                  "metadata"
                  "name"
                ];
              };
              description = "Labels for every metric of this kind, each read from a field of the object. Without a label that tells two objects apart, their series are the same, and Prometheus keeps one of them.";
            };
            metrics = lib.mkOption {
              type = lib.types.nonEmptyListOf (lib.types.attrsOf lib.types.anything);
              description = "The metrics, as kube-state-metrics' custom resource configuration writes them (`name`, `help`, and `each`).";
            };
          };
        }
      );
      default = { };
      example = {
        "certificates.cert-manager.io" = {
          kind = "Certificate";
          version = "v1";
          metricNamePrefix = "certificate";
          labelsFromPath = {
            namespace = [
              "metadata"
              "namespace"
            ];
            name = [
              "metadata"
              "name"
            ];
          };
          metrics = [
            {
              name = "not_after_timestamp_seconds";
              help = "When the certificate ends, as a Unix time.";
              each = {
                type = "Gauge";
                gauge.path = [
                  "status"
                  "notAfter"
                ];
              };
            }
          ];
        };
      };
      description = "More metrics to read from custom resources, keyed by the name of the kind's CustomResourceDefinition (`<plural>.<group>`). Kix lets kube-state-metrics list and watch each kind in every namespace. The kinds need not come from Kix.";
    };
    metrics = kix.options.monitor;
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        ...
      }:
      let
        k8sVersion = clusterConfig.k8sVersion or null;

        # Name the first Kubernetes version that serves the API a collector
        # reads, for the collectors that read admissionregistration.k8s.io/v1
        # kinds newer than the oldest Kubernetes Kix runs against. Kubernetes
        # 1.34 and 1.35 serve MutatingAdmissionPolicy as v1beta1 only.
        collectorsSince = {
          mutatingadmissionpolicies = "1.36";
          mutatingadmissionpolicybindings = "1.36";
        };
        # A cluster with no `k8sVersion` keeps every collector.
        served =
          collector:
          !(collectorsSince ? ${collector})
          || k8sVersion == null
          || kix.versionAtLeast k8sVersion collectorsSince.${collector} != false;

        # Upstream's default collectors (DefaultResources in
        # pkg/options/resource.go). Move the list with `release`.
        defaultCollectors = [
          "certificatesigningrequests"
          "configmaps"
          "cronjobs"
          "daemonsets"
          "deployments"
          "endpointslices"
          "horizontalpodautoscalers"
          "ingresses"
          "jobs"
          "leases"
          "limitranges"
          "mutatingadmissionpolicies"
          "mutatingadmissionpolicybindings"
          "mutatingwebhookconfigurations"
          "namespaces"
          "networkpolicies"
          "nodes"
          "persistentvolumes"
          "persistentvolumeclaims"
          "poddisruptionbudgets"
          "pods"
          "replicasets"
          "replicationcontrollers"
          "resourcequotas"
          "secrets"
          "services"
          "statefulsets"
          "storageclasses"
          "validatingadmissionpolicies"
          "validatingadmissionpolicybindings"
          "validatingwebhookconfigurations"
          "volumeattachments"
        ];
        servedCollectors = builtins.filter served defaultCollectors;

        # kube-state-metrics parses flags with cobra and pflag
        # (pkg/options/options.go upstream).
        args = kix.mergeArgs {
          inherit scope;
          parser = "gnu";
          args = [
            {
              flags = [ "--port=${toString metricsPort}" ];
              reason = "the probes and the Service use port ${toString metricsPort}.";
            }
            {
              flags = [ "--telemetry-port=${toString telemetryPort}" ];
              reason = "the Service uses port ${toString telemetryPort}.";
            }
            # `--resources` in `extraArgs` replaces the package's choice.
            {
              defaults = lib.optional (
                servedCollectors != defaultCollectors
              ) "--resources=${lib.concatStringsSep "," servedCollectors}";
            }
            {
              names = [
                "--shard"
                "--total-shards"
              ];
              reason = "this package runs a single unsharded kube-state-metrics replica.";
            }
            # The pod may start before the deploy creates the ConfigMap.
            {
              defaults = [
                "--custom-resource-state-config-file=${customResourceConfigDir}/${customResourceConfig.configKey}"
                "--continue-without-custom-resource-state-config-file"
              ];
            }
          ];
        } config.extraArgs;

        ownConfigFlags = builtins.filter (lib.hasPrefix "--custom-resource-state-config") config.extraArgs;

        # The entries of `customResources` for the configuration the library
        # writes.
        customResourceEntries = lib.mapAttrsToList (
          crd: resource:
          let
            parts = builtins.match "([^.]+)\\.(.+)" crd;
            group = builtins.elemAt parts 1;
          in
          if parts == null then
            scope.fail {
              message = "customResources.\"${crd}\" is not the name of a CustomResourceDefinition.";
              fix = "Write the key as <plural>.<group>, such as \"certificates.cert-manager.io\".";
            }
          else
            {
              inherit group;
              plural = builtins.head parts;
              resource = {
                groupVersionKind = {
                  inherit group;
                  inherit (resource) version kind;
                };
                inherit (resource)
                  metricNamePrefix
                  commonLabels
                  labelsFromPath
                  metrics
                  ;
              };
            }
        ) config.customResources;

        probe = {
          httpGet = {
            path = "/healthz";
            port = "http-metrics";
          };
          initialDelaySeconds = 5;
          periodSeconds = 10;
        };

        inherit (scope.rbac)
          group
          core
          grant
          watch
          mkClusterRoleSet
          ;

        apps = group "apps" [
          "statefulsets"
          "deployments"
          "replicasets"
          "daemonsets"
        ];
        batch = group "batch" [
          "jobs"
          "cronjobs"
        ];
        autoscaling = group "autoscaling" [ "horizontalpodautoscalers" ];
        policy = group "policy" [ "poddisruptionbudgets" ];
        certs = group "certificates.k8s.io" [
          "certificatesigningrequests"
          "clustertrustbundles"
        ];
        discovery = group "discovery.k8s.io" [ "endpointslices" ];
        storage = group "storage.k8s.io" [
          "storageclasses"
          "volumeattachments"
          "volumeattributesclasses"
        ];
        admReg = group "admissionregistration.k8s.io" [
          "mutatingadmissionpolicies"
          "mutatingadmissionpolicybindings"
          "mutatingwebhookconfigurations"
          "validatingadmissionpolicies"
          "validatingadmissionpolicybindings"
          "validatingwebhookconfigurations"
        ];
        net = group "networking.k8s.io" [
          "networkpolicies"
          "ingresses"
          "ingressclasses"
        ];
        coord = group "coordination.k8s.io" [ "leases" ];
        dra = group "resource.k8s.io" [
          "deviceclasses"
          "devicetaintrules"
          "resourceclaims"
          "resourceclaimtemplates"
          "resourceslices"
        ];
        rbacGroup = group "rbac.authorization.k8s.io" [
          "clusterroles"
          "clusterrolebindings"
          "roles"
          "rolebindings"
        ];

        # Upstream's examples/standard/cluster-role.yaml without tokenreviews
        # and subjectaccessreviews, which only `--auth-filter` uses.
        clusterRoles = mkClusterRoleSet scope {
          subjects = [
            {
              kind = "ServiceAccount";
              name = self.serviceAccount.out.name;
              namespace = scope.namespaceName;
            }
          ];
          labels = scope.selectorLabels;
          roles = {
            "${name}" = grant (
              [
                (core.configmaps |> watch)
                (core.secrets |> watch)
                (core.nodes |> watch)
                (core.pods |> watch)
                (core.services |> watch)
                (core "resourcequotas" |> watch)
                (core "replicationcontrollers" |> watch)
                (core "limitranges" |> watch)
                (core.persistentvolumeclaims |> watch)
                (core.persistentvolumes |> watch)
                (core.namespaces |> watch)
                (core.endpoints |> watch)
                (discovery.endpointslices |> watch)
                (core.serviceaccounts |> watch)
                (apps.statefulsets |> watch)
                (apps.deployments |> watch)
                (apps.replicasets |> watch)
                (apps.daemonsets |> watch)
                (batch.jobs |> watch)
                (batch.cronjobs |> watch)
                (autoscaling.horizontalpodautoscalers |> watch)
                (policy.poddisruptionbudgets |> watch)
                (certs.certificatesigningrequests |> watch)
                (certs.clustertrustbundles |> watch)
                (storage.storageclasses |> watch)
                (storage.volumeattachments |> watch)
                (storage.volumeattributesclasses |> watch)
                (admReg.mutatingwebhookconfigurations |> watch)
              ]
              # Grant the admission policy kinds only where a collector reads
              # them.
              ++ map (collector: admReg.${collector} |> watch) (
                builtins.filter served (builtins.attrNames collectorsSince)
              )
              ++ [
                (admReg.validatingadmissionpolicies |> watch)
                (admReg.validatingadmissionpolicybindings |> watch)
                (admReg.validatingwebhookconfigurations |> watch)
                (net.networkpolicies |> watch)
                (net.ingresses |> watch)
                (net.ingressclasses |> watch)
                (coord.leases |> watch)
                (dra.deviceclasses |> watch)
                (dra.devicetaintrules |> watch)
                (dra.resourceclaims |> watch)
                (dra.resourceclaimtemplates |> watch)
                (dra.resourceslices |> watch)
                (rbacGroup.clusterroles |> watch)
                (rbacGroup.clusterrolebindings |> watch)
                (rbacGroup.roles |> watch)
                (rbacGroup.rolebindings |> watch)
              ]
            );
          };
        };

      in
      {
        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
        };

        deployment = scope.mkDeployment {
          inherit name;
          availability = {
            max = "none";
            reason = "This package runs kube-state-metrics without sharding, so multiple pods would export duplicate metric series for every cluster object.";
          };
          spec = {
            replicas = 1;
            selector.matchLabels = scope.selectorLabels;
            template.spec = {
              serviceAccountName = self.serviceAccount.out.name;
              # Kubernetes' default; kube-state-metrics holds no state to drain.
              terminationGracePeriodSeconds = 30;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 65534;
                fsGroup = 65534;
              };
              containers = [
                {
                  name = "kube-state-metrics";
                  image = kix.image.ref config.image;
                  imagePullPolicy = config.image.pullPolicy;
                  inherit args;
                  ports = [
                    (kix.port "http-metrics" metricsPort)
                    (kix.port "telemetry" telemetryPort)
                  ];
                  resources = config.resources;
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    readOnlyRootFilesystem = true;
                    capabilities.drop = [ "ALL" ];
                  };
                  livenessProbe = probe;
                  readinessProbe = probe;
                  # kube-state-metrics watches the folder for changes, which
                  # a `subPath` mount would not show.
                  volumeMounts = [
                    {
                      name = "custom-resources";
                      mountPath = customResourceConfigDir;
                      readOnly = true;
                    }
                  ];
                }
              ];
              volumes = [
                {
                  name = "custom-resources";
                  configMap = {
                    # The library writes it after the packages are built, so
                    # no `out` names it.
                    name = kix.untrackedRef customResourceConfig.configMapName;
                    optional = true;
                  };
                }
              ];
              nodeSelector."kubernetes.io/os" = "linux";
            };
          };
        };

        service =
          self.deployment
          |> kix.service.fromWorkload {
            inherit name;
            ports = [
              {
                name = "http-metrics";
                port = metricsPort;
                targetPort = "http-metrics";
                protocol = "TCP";
              }
              {
                name = "telemetry";
                port = telemetryPort;
                targetPort = "telemetry";
                protocol = "TCP";
              }
            ];
          }
          |> scope.mkResource;

        root = {
          resource = self.service;
          out = {
            version = kix.image.version config.image;
            customResourceMetrics = customResourceConfig // {
              serviceAccountName = self.serviceAccount.out.name;
              entries =
                if customResourceEntries != [ ] && ownConfigFlags != [ ] then
                  scope.fail {
                    message = "extraArgs sets ${builtins.head ownConfigFlags}, which replaces the file that customResources writes to.";
                    fix = "Move that configuration into customResources, or remove customResources.";
                  }
                else
                  customResourceEntries;
            };
          };
          requires = [
            self.serviceAccount
            self.deployment
          ];
        };
      }
      // clusterRoles
    )

    # The series carry the `namespace` and `pod` of the objects they
    # describe. Without honorLabels, Prometheus renames them to
    # `exported_namespace` and `exported_pod`.
    (kix.monitor {
      service = "service";
      port = "http-metrics";
      honorLabels = true;
    })
  ];
}
