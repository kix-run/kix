# mariadb-operator: the community MariaDB operator, which runs MariaDB servers
# declared as k8s.mariadb.com custom resources. It is a separate project from
# MariaDB's commercial Enterprise operator.
#
# The package applies the k8s.mariadb.com CustomResourceDefinitions (crds/),
# the controller's roles (rbac/), and three Deployments that run one image,
# as in upstream's chart:
#   <instance>                  the controller, which reconciles every kind.
#   <instance>-webhook          the validating admission webhook.
#   <instance>-cert-controller  issues the webhook's CA and certificate into
#                               the Secrets <instance>-webhook-ca and
#                               <instance>-webhook-cert, renews them, and
#                               writes the CA into the webhook configuration.
# cert-manager is not needed. Kix never sets `caBundle`, so the
# cert-controller is its only writer.
#
# Every webhook entry has failurePolicy Fail, and until the cert-controller
# has written its caBundle the API server cannot call it, so a custom
# resource created in that window is refused. Every CRD handle in
# `out.crds` therefore adds the webhook-check Job to the requires of each
# custom resource built from it. The Job runs a server-side dry-run create of
# a MariaDB, which succeeds only once the webhook answers.
#
# A ValidatingAdmissionPolicy, `<instance>-topology`, refuses to turn
# replication on or off for a MariaDB that exists. The operator accepts the
# change and loses data by it: servers it adds to a single one start empty,
# and a set reduced to one keeps the first server, which may be a replica that
# is behind. A second policy, `<instance>-existing-data`, refuses to create a
# MariaDB over the volume claims of an earlier one of the same name, unless its
# definition names the server to start from (`existingData` of
# mariadb-cluster).
#
# A cluster runs one instance (`conflictsWith`): the definitions and the
# webhook configuration are cluster-wide, and the leader election leases have
# fixed names (cmd/controller/main.go and cert_controller.go upstream). The
# controller watches every namespace. WATCH_NAMESPACE is not set, because the
# ClusterRole and the webhook stay cluster-wide.
#
# Minimal instance:
#
#   instances.mariadb-system.mariadb-operator.package = packages.experimental.mariadb-operator;
#
# Dependencies:
#   prometheus (optional)   ServiceMonitors for the three Deployments (TCP
#                           8080) and alert rules while `metrics.enabled`.
#
# Replicas: one controller at availability none, two from pod up, with a leader
# elected, because no replica is promoted while no controller runs. The webhook
# has two from pod up, because every write of a MariaDB object fails while no
# replica answers. The cert-controller has one at none and pod, and two from
# node up.
#
# Escape hatches: `extraArgs` (controller flags from cmd/controller/main.go,
# such as --requeue-sql or --log-level), `webhookCheck.image`, and the
# instance's `partsOverlays`.
#
# `out`:
#   out.crds.<Kind>   CRD handles for scope.mkCR: MariaDB, Database, User,
#                     Grant, PhysicalBackup, and PointInTimeRecovery. Use
#                     mariadb-cluster and mariadb-database rather than
#                     building these directly.
#   out.operandSelectors.cluster crName
#                     the labels of a MariaDB's server pods.
#   out.serverVersions
#                     the MariaDB minors this release carries a container
#                     entrypoint for (pkg/embed/mariadb-docker upstream).
#   out.image         the image, which mariadb-cluster also gives to the agent
#                     and the init container of each server.
#   out.existingDataAnnotation
#                     the annotation that lets a MariaDB take over claims.
#   out.podSelector   the controller pods' labels.
#   out.release       the mariadb-operator release.
#   out.version       the mariadb-operator version `image.tag` names.
#
# Network policy: the API server may reach the webhook's pods on TCP 9443. The
# controller's connections to the servers come from mariadb-cluster.
#
# Alerts, with a prometheus dependency and `metrics.enabled`:
#   MariaDBOperatorDown (critical)             no controller replica answers a
#                                              scrape, so a failed primary is
#                                              not replaced.
#   MariaDBOperatorReconcileErrors (warning)   reconciles of one kind fail
#                                              for 15 minutes.
#   MariaDBOperatorWebhookDown (warning)       no webhook replica answers a
#                                              scrape, so the API server
#                                              refuses changes to MariaDB
#                                              objects.
#   MariaDBOperatorCertificateErrors (warning) the cert-controller fails to
#                                              issue, renew, or inject the
#                                              webhook's certificate.
# The controller exports no metric about the servers themselves; their alerts
# are in mariadb-cluster. Fewer ready replicas than desired is left to
# prometheus-default-rules (KubeDeploymentReplicasMismatch).
#
# Limits: Backup, Restore, SqlJob, Connection, ExternalMariaDB, and MaxScale
# have definitions, because the controller watches them, and no handle.
# MaxScale is under the Business Source License, which is not an open source
# licence (docs/maxscale.md upstream), and no Kix package uses it. The
# controller requires the names of the MaxScale images in its environment and
# pulls neither. The metrics endpoints are served over plain HTTP.
#
# root = the controller Deployment; the webhook check runs after it.
#
# Moving to another release: set `release` and the digest of `image`
# (`crane digest ghcr.io/mariadb-operator/mariadb-operator:<release>`), move
# the tag in crds/sources.txt and rbac/sources.txt, run
# `uv run scripts/vendor-crds.py mariadb-operator`, compare webhook.nix and the
# Deployment below with deploy/charts/mariadb-operator/templates, and compare
# `relatedImages` and `serverVersions` with `config` in the chart's values.yaml
# and pkg/embed/mariadb-docker. Then run the kix-lib test
# mariadb-operator-sources-match-release and every-package-evaluates.
#
# Upgrades: a new operator release may change the pods it renders. With
# `updateStrategy.autoUpdateDataPlane` off, which mariadb-cluster leaves off, the
# agent and init containers of running servers keep their image until
# mariadb-cluster names the new one, which it does in the same deploy. Each
# server then restarts, replicas first and the primary last. Upstream
# publishes notes for releases that need a manual step in docs/releases; read
# the one for each release between the two.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  # meta.version, the default image.tag, and the tag in crds/sources.txt and
  # rbac/sources.txt.
  release = "26.10.2";

  name = scope.instanceName;
  ns = scope.namespaceName;

  group = "k8s.mariadb.com";
  vendored = plural: (builtins.fromJSON (builtins.readFile ./crds/${plural}.${group}.json)).spec;

  metricsPort = 8080;
  webhookPort = 9443;
  metricsServiceName = "${name}-metrics";
  certControllerMetricsServiceName = "${name}-cert-controller-metrics";
  # The webhook entries and the cert-controller's flags name the Service
  # without its context: the Service selects the webhook pods, which wait for
  # the certificate the cert-controller issues, so a reference would close a
  # cycle.
  webhookServiceName = "${name}-webhook";
  topologyPolicyName = "${name}-topology";
  existingDataPolicyName = "${name}-existing-data";

  labelsFor = component: scope.selectorLabels // { "app.kubernetes.io/component" = component; };

  podSecurityContext = {
    runAsNonRoot = true;
    # The image's user.
    runAsUser = 65532;
    runAsGroup = 65532;
    seccompProfile.type = "RuntimeDefault";
  };
  containerSecurityContext = {
    allowPrivilegeEscalation = false;
    capabilities.drop = [ "ALL" ];
    readOnlyRootFilesystem = true;
  };

  fieldRef = path: { valueFrom.fieldRef.fieldPath = path; };

  # The values of `config` in the chart's values.yaml at `release`. The
  # controller exits when one is missing. mariadb-cluster names every image it
  # uses, so these apply only to objects created outside it.
  relatedImages = {
    MARIADB_DEFAULT_VERSION = "12.3";
    MARIADB_GALERA_LIB_PATH = "/usr/lib/galera/libgalera_smm.so";
    RELATED_IMAGE_MARIADB = "docker.io/library/mariadb:12.3.3@sha256:4aaf88b3106382c8c18e49f0cec60267be618fc22f858c4503afb2a2555afed3";
    RELATED_IMAGE_MARIADB_NAME = "docker.io/library/mariadb";
    RELATED_IMAGE_EXPORTER = "docker.io/prom/mysqld-exporter:v0.15.1@sha256:7211a617ec657701ca819aa0ba28e1d5750f5bf2c1391b755cc4a48cc360b0fa";
    RELATED_IMAGE_MAXSCALE = "docker.io/mariadb/maxscale:23.08.13-2";
    RELATED_IMAGE_EXPORTER_MAXSCALE = "docker.io/mariadb/maxscale-prometheus-exporter-ubi:v0.0.1";
  };

  serverVersions = [
    "10.6"
    "10.11"
    "11.4"
    "11.8"
    "12.1"
    "12.2"
    "12.3"
  ];

  # Marks a MariaDB whose definition says that it takes over volume claims.
  existingDataAnnotation = "mariadb-cluster/existing-data";

  operandSelectors = {
    # pkg/builder/labels/labels.go upstream.
    cluster = crName: {
      "app.kubernetes.io/name" = "mariadb";
      "app.kubernetes.io/instance" = crName;
    };
  };

  hasMetrics = config: prometheus: config.metrics.enabled && prometheus != null;

  metricsServiceFor =
    serviceName: workload: labels:
    workload
    |> kix.service.fromWorkload {
      name = serviceName;
      inherit labels;
      ports = [
        {
          name = "metrics";
          port = metricsPort;
          targetPort = "metrics";
          protocol = "TCP";
        }
      ];
    }
    |> scope.mkResource;

  subjectsFor = serviceAccount: [
    {
      kind = "ServiceAccount";
      name = serviceAccount.out.name;
      namespace = ns;
    }
  ];
in
{
  meta = {
    version = release;
    description = "Community MariaDB operator: runs MariaDB servers declared as k8s.mariadb.com resources";
    owner = "platform";
    defaultAliases = [ "mariadbOperator" ];
    conflictsWith = [
      {
        key = "cluster:mariadbOperator";
        reason = "mariadb-operator watches k8s.mariadb.com resources in every namespace, and its definitions exist once per cluster, so two instances would manage the same servers.";
      }
    ];
    # The operator reads the k8s.mariadb.com/watch label on Secrets and the
    # k8s.mariadb.com/webhook annotation on webhook configurations.
    annotationDomains = [ "k8s.mariadb.com" ];
    # The README's Kubernetes compatibility section names 1.31 or later and no
    # upper bound. No older version is known to fail.
    k8s.supported = {
      minVersion = "1.31";
      source = "the Kubernetes compatibility section of the mariadb-operator ${release} README";
    };
  };

  assertions =
    { config, ... }:
    [
      (kix.image.checkRelease {
        inherit (config) image;
        inherit release;
        reason = "the CRDs in kix/packages/experimental/mariadb-operator/crds and the roles in its rbac directory come from mariadb-operator ${release}";
        fix = "To update this package to another version, follow the instructions at the top of kix/packages/experimental/mariadb-operator/default.nix.";
      })
    ];

  options = {
    image = kix.options.image {
      repository = "ghcr.io/mariadb-operator/mariadb-operator";
      tag = release;
      digest = "sha256:f4b1f260a85f52ba54e537eb18ec9f7502aaa5d3234ce84f07cc43481d6a3076";
      description = "Image of the controller, the webhook, and the cert-controller. Its major.minor must be the package's release. Every MariaDB pod also runs it as an init container and, with replication, as the agent beside the server.";
    };

    # Upstream sets no values. The controller caches every Secret, ConfigMap,
    # and pod in the cluster, so its memory grows with them.
    resources = kix.options.resources {
      requests = {
        cpu = "50m";
        memory = "128Mi";
      };
      limits = {
        cpu = "1";
        memory = "512Mi";
      };
      description = "Resource requests and limits for the controller. It caches every Secret, ConfigMap, and pod in the cluster, so raise `limits.memory` on a large cluster. Each field keeps its default until set, and null removes a default.";
    };

    webhook.resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "32Mi";
      };
      limits = {
        cpu = "200m";
        memory = "128Mi";
      };
      description = "Resource requests and limits for the admission webhook. Each field keeps its default until set, and null removes a default.";
    };

    certController.resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "64Mi";
      };
      limits = {
        cpu = "200m";
        memory = "256Mi";
      };
      description = "Resource requests and limits for the cert-controller. It caches every Secret in the cluster. Each field keeps its default until set, and null removes a default.";
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "--requeue-sql=1h"
        "--log-level=debug"
      ];
      description = "Flags added to the controller's arguments, from cmd/controller/main.go in mariadb-operator. The flags the package sets or refuses fail with the reason.";
    };

    webhookCheck = kix.options.webhookCheck;

    metrics = kix.options.monitor;
  };

  build = [
    (import ./webhook.nix {
      inherit
        group
        metricsPort
        webhookPort
        webhookServiceName
        certControllerMetricsServiceName
        labelsFor
        podSecurityContext
        containerSecurityContext
        subjectsFor
        metricsServiceFor
        hasMetrics
        ;
    })

    (
      {
        self,
        config,
        clusterConfig,
        prometheus ? null,
        ...
      }:
      let
        image = kix.image.ref config.image;

        args = kix.mergeArgs {
          inherit scope;
          parser = "gnu";
          args = [
            {
              flags = [ "--metrics-addr=:${toString metricsPort}" ];
              reason = "the probes, the metrics Service, and the container's port use port ${toString metricsPort}.";
            }
            {
              flags = [ "--leader-elect" ];
              reason = "leader election keeps one controller active while a rollout or a second replica runs another.";
            }
            {
              names = [
                "--webhook"
                "--webhook-port"
                "--webhook-cert-dir"
              ];
              reason = "the ${name}-webhook Deployment serves the admission webhook.";
            }
          ];
        } config.extraArgs;

        # Every custom resource of a kind with a handle waits for the check.
        checked = [
          self.webhookCheck
          self.topologyPolicyBinding
          self.existingDataPolicyBinding
        ];
        # The webhook admits the update that removes a finalizer, so a prune
        # deletes custom resources before it deletes either workload.
        controller = [
          self.deployment
          self.webhookDeployment
        ];
        ready = {
          condition = {
            type = "Ready";
            status = "True";
          };
          # No kind reports a generation.
          observedGeneration = false;
        };
        noPods = _: { };
      in
      {
        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
        };

        # Upstream's chart also binds system:auth-delegator, whose two rules
        # this role already contains.
        clusterRole = scope.rbac.mkClusterRoleSet scope {
          subjects = subjectsFor self.serviceAccount;
          roles.${name} = (scope.rbac.vendored ./rbac/clusterrole-manager-role.json).rules;
        };

        leaderElectionRole = scope.rbac.mkRoleSet scope {
          subjects = subjectsFor self.serviceAccount;
          roles."${name}-leader-election" = (scope.rbac.vendored ./rbac/role-leader-election-role.json).rules;
        };

        # The controller watches every kind, so every definition is applied,
        # with or without a handle.
        crds = {
          mariadbs = scope.mkCRD {
            spec = vendored "mariadbs";
            inherit controller;
            crRequires = checked;
            holdsData = true;
            readiness = ready // {
              # States that last until someone changes the object or deletes
              # volume claims. The operator restores a backup only into a
              # MariaDB without claims (mariadb_controller_init.go upstream).
              # It fills a new replica only from a physical backup and into a
              # new claim (mariadb_controller_scale_out.go). It replays binary
              # logs only from a bucket that holds them and up to the last
              # one (mariadb_controller_pitr.go).
              failed =
                map
                  (reason: {
                    condition = {
                      type = "Ready";
                      status = "False";
                      inherit reason;
                    };
                  })
                  [
                    "InitError"
                    "ReplayBinlogsError"
                    "ScaleOutError"
                  ];
            };
            # Server pods archive binary logs to the store a
            # PointInTimeRecovery names, and restore Jobs, which carry the
            # server's labels, read the store in `bootstrapFrom`.
            factBehavior = {
              endpoint = "terminate";
              podSelector = cr: operandSelectors.cluster cr.metadata.name;
            };
            # Count the server pods with their agent, one volume claim each,
            # the exporter pod, and the Services. Short-lived Jobs are left
            # out.
            usesAtLeast =
              cr:
              let
                spec = cr.spec or { };
                replicas = spec.replicas or 1;
                replication = spec.replication or { };
                galera = spec.galera or { };
                ha = (replication.enabled or false) || (galera.enabled or false);
                agent = replication.agent or galera.agent or { };
                size = spec.storage.size or null;
                metrics = spec.metrics or { };
              in
              kix.usage.add (
                [
                  (kix.usage.times replicas (
                    kix.usage.ofPod (
                      [ { resources = spec.resources or { }; } ]
                      ++ lib.optional ha { resources = agent.resources or { }; }
                    )
                  ))
                  {
                    services = 2 + (if ha then 2 else 0) + (if metrics.enabled or false then 1 else 0);
                  }
                ]
                ++ lib.optional (metrics.enabled or false) (
                  kix.usage.ofPod [ { resources = metrics.exporter.resources or { }; } ]
                )
                ++ lib.optional (size != null) (
                  kix.usage.times replicas {
                    persistentvolumeclaims = 1;
                    "requests.storage" = size;
                  }
                )
              );
          };

          # Deleting a Database drops the database unless its cleanupPolicy is
          # Skip. With Skip, a renamed Database still leaves the application
          # with an empty one, so both count as holding data. A change of
          # characterSet or collate is left to the webhook, which refuses it:
          # a new Database object does not alter a database that exists.
          databases = scope.mkCRD {
            spec = vendored "databases";
            inherit controller;
            crRequires = checked;
            readiness = ready;
            holdsData = true;
            replaceOnChange = [
              "spec.name"
              "spec.mariaDbRef"
            ];
            usesAtLeast = noPods;
          };
          users = scope.mkCRD {
            spec = vendored "users";
            inherit controller;
            crRequires = checked;
            readiness = ready;
            holdsData = false;
            replaceOnChange = [
              "spec.name"
              "spec.host"
              "spec.mariaDbRef"
              # The operator never writes REQUIRE NONE (pkg/sql/sql.go
              # upstream), so a user loses a requirement only by being created
              # again.
              "spec.require"
            ];
            usesAtLeast = noPods;
          };
          grants = scope.mkCRD {
            spec = vendored "grants";
            inherit controller;
            crRequires = checked;
            readiness = ready;
            holdsData = false;
            replaceOnChange = [
              "spec.database"
              "spec.table"
              "spec.username"
              "spec.host"
              "spec.grantOption"
              "spec.mariaDbRef"
            ];
            usesAtLeast = noPods;
          };

          # Backups in an object store outlive the object. A volume claim or
          # a volume snapshot belongs to it and is deleted with it.
          physicalBackups = scope.mkCRD {
            spec = vendored "physicalbackups";
            inherit controller;
            crRequires = checked;
            holdsData = cr: cr.spec.storage ? persistentVolumeClaim || cr.spec.storage ? volumeSnapshot;
            # A backup that runs once completes. The condition also turns True
            # when its Job fails (pkg/condition/complete.go upstream).
            readiness = {
              condition = {
                type = "Complete";
                status = "True";
              };
              observedGeneration = false;
              failed = [
                {
                  condition = {
                    type = "Complete";
                    status = "True";
                    reason = "JobFailed";
                  };
                }
              ];
            };
            factBehavior = {
              endpoint = "terminate";
              podSelector = cr: cr.spec.podMetadata.labels;
            };
            replaceOnChange = [
              "spec.mariaDbRef"
              "spec.schedule.cron"
              "spec.storage"
              "spec.stagingStorage"
            ];
            usesAtLeast = noPods;
          };
          # The object reports no condition. The MariaDB that archives to it
          # does.
          pointInTimeRecoveries = scope.mkCRD {
            spec = vendored "pointintimerecoveries";
            inherit controller;
            crRequires = checked;
            holdsData = false;
            usesAtLeast = noPods;
          };
        }
        // lib.genAttrs [ "backups" "connections" "externalmariadbs" "maxscales" "restores" "sqljobs" ] (
          plural:
          scope.mkCRD {
            spec = vendored plural;
            inherit controller;
            holdsData = false;
          }
        );

        # Upstream's scale-out copies data only when replication has run before
        # (isScalingOut in internal/controller/mariadb_controller_scale_out.go).
        topologyPolicy = scope.mkClusterResource {
          apiVersion = "admissionregistration.k8s.io/v1";
          kind = "ValidatingAdmissionPolicy";
          name = topologyPolicyName;
          spec = {
            failurePolicy = "Fail";
            matchConstraints.resourceRules = [
              {
                apiGroups = [ group ];
                apiVersions = [ "v1alpha1" ];
                resources = [ "mariadbs" ];
                operations = [ "UPDATE" ];
              }
            ];
            validations = [
              {
                expression = "object.spec.?replication.?enabled.orValue(false) == oldObject.spec.?replication.?enabled.orValue(false)";
                reason = "Invalid";
                message = "This MariaDB cannot change between one server and several. Servers added to a single one would start without its data. To keep the number of servers, set replicas on the mariadb-cluster instance (replicas = 1 for one server). To change it, create a second instance and restore a backup of this one into it. The header of kix/packages/experimental/mariadb-cluster/default.nix has the steps.";
              }
            ];
          };
        };
        topologyPolicyBinding = scope.mkClusterResource {
          apiVersion = "admissionregistration.k8s.io/v1";
          kind = "ValidatingAdmissionPolicyBinding";
          name = topologyPolicyName;
          spec = {
            policyName = self.topologyPolicy.out.name;
            validationActions = [ "Deny" ];
          };
        };

        # The operator starts a MariaDB without a status from server 0, and
        # treats the other servers as its replicas (defaultPrimary in
        # internal/controller/mariadb_controller_status.go upstream). Claims
        # of an earlier MariaDB may hold newer data on another server, and
        # that data would be deleted. The API server evaluates the
        # expression once for each claim.
        existingDataPolicy = scope.mkClusterResource {
          apiVersion = "admissionregistration.k8s.io/v1";
          kind = "ValidatingAdmissionPolicy";
          name = existingDataPolicyName;
          spec = {
            failurePolicy = "Fail";
            paramKind = {
              apiVersion = "v1";
              kind = "PersistentVolumeClaim";
            };
            matchConstraints.resourceRules = [
              {
                apiGroups = [ group ];
                apiVersions = [ "v1alpha1" ];
                resources = [ "mariadbs" ];
                operations = [ "CREATE" ];
              }
            ];
            validations = [
              {
                expression = "!params.metadata.name.matches('^storage-' + object.metadata.name + '-[0-9]+$') || '${existingDataAnnotation}' in object.metadata.?annotations.orValue({})";
                reason = "Invalid";
                messageExpression = "'The volume claim ' + params.metadata.name + ' in namespace ' + params.metadata.namespace + ' holds the data of an earlier MariaDB with the name ' + object.metadata.name + '. To use that data, set existingData on the mariadb-cluster instance, which names the server to start from. To start without it, use another instance name, or delete the claims storage-' + object.metadata.name + '-<number> and their data.'";
              }
            ];
          };
        };
        existingDataPolicyBinding = scope.mkClusterResource {
          apiVersion = "admissionregistration.k8s.io/v1";
          kind = "ValidatingAdmissionPolicyBinding";
          name = existingDataPolicyName;
          spec = {
            policyName = self.existingDataPolicy.out.name;
            # The claims in the namespace of the MariaDB.
            paramRef = {
              selector.matchLabels."pvc.k8s.mariadb.com/role" = "storage";
              parameterNotFoundAction = "Allow";
            };
            validationActions = [ "Deny" ];
          };
        };

        deployment = scope.mkDeployment {
          inherit name;
          requires = builtins.attrValues self.crds ++ builtins.attrValues self.clusterRole;
          spec = {
            replicas = kix.availability.pick availability {
              none = 1;
              pod = 2;
              node = 2;
              zone = 2;
            };
            selector.matchLabels = labelsFor "controller";
            template.spec = {
              serviceAccount = self.serviceAccount;
              # The chart's value.
              terminationGracePeriodSeconds = 10;
              securityContext = podSecurityContext;
              containers = [
                {
                  name = "controller";
                  inherit image args;
                  imagePullPolicy = config.image.pullPolicy;
                  env = kix.mkEnvVars (
                    relatedImages
                    // {
                      # The DNS domain, which certificates and connection
                      # addresses carry.
                      CLUSTER_NAME = clusterConfig.clusterDomain;
                      MARIADB_OPERATOR_IMAGE = image;
                      # Agents accept only the token of this ServiceAccount.
                      MARIADB_OPERATOR_NAME = fieldRef "spec.serviceAccountName";
                      MARIADB_OPERATOR_NAMESPACE = fieldRef "metadata.namespace";
                      MARIADB_OPERATOR_SA_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/token";
                    }
                  );
                  ports = [ (kix.port "metrics" metricsPort) ];
                  # The controller registers no health checks, so its health
                  # port answers 404. The metrics server starts with the
                  # manager, on every replica.
                  startupProbe = {
                    httpGet = {
                      path = "/metrics";
                      port = "metrics";
                    };
                    periodSeconds = 5;
                    failureThreshold = 24;
                  };
                  livenessProbe = {
                    httpGet = {
                      path = "/metrics";
                      port = "metrics";
                    };
                    periodSeconds = 20;
                    timeoutSeconds = 5;
                  };
                  readinessProbe = {
                    httpGet = {
                      path = "/metrics";
                      port = "metrics";
                    };
                    timeoutSeconds = 5;
                  };
                  resources = config.resources;
                  securityContext = containerSecurityContext;
                }
              ];
            };
          };
        };

        metricsService =
          if hasMetrics config prometheus then
            metricsServiceFor metricsServiceName self.deployment (labelsFor "controller")
          else
            null;

        root = {
          resource = self.deployment;
          requires = builtins.filter (r: r != null) (
            [
              self.webhookService
              self.webhookDeployment
              self.certControllerDeployment
              self.metricsService
              self.certControllerMetricsService
              self.topologyPolicyBinding
              self.existingDataPolicyBinding
              self.webhookIngressPolicy
            ]
            ++ builtins.attrValues self.leaderElectionRole
          );
          postHooks = [ self.webhookCheck ];
          out = {
            crds = {
              MariaDB = self.crds.mariadbs;
              Database = self.crds.databases;
              User = self.crds.users;
              Grant = self.crds.grants;
              PhysicalBackup = self.crds.physicalBackups;
              PointInTimeRecovery = self.crds.pointInTimeRecoveries;
            };
            inherit
              image
              existingDataAnnotation
              operandSelectors
              release
              serverVersions
              ;
            version = kix.image.version config.image;
            podSelector = self.deployment.out.selector;
          };
        };
      }
    )

    (kix.webhookCheck {
      labels = labelsFor "webhook-check";
      objects =
        { self, ... }:
        [
          {
            crd = self.crds.mariadbs;
            spec = {
              rootEmptyPassword = true;
              storage.size = "1Gi";
            };
          }
        ];
      rerunOn =
        { self, ... }:
        {
          webhook-deployment = self.webhookDeployment;
          webhook-service = self.webhookService;
          cert-controller = self.certControllerDeployment;
          validating-webhook = self.validatingWebhook;
          existing-data-policy = self.existingDataPolicy;
        };
      # The dry run also passes through the policy that reads volume claims. An
      # API server that has not loaded the claims yet refuses every create, so
      # the check holds back the first MariaDB until it has.
      requires = { self, ... }: [ self.existingDataPolicyBinding ];
    })

    # DI passes a build function only the arguments its formals name, so each
    # wrapper names every argument kix.monitor reads.
    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      let
        sel = ''namespace="${ns}",service="${metricsServiceName}"'';
      in
      kix.monitor {
        service = "metricsService";
        alerts = {
          MariaDBOperatorDown = {
            expr = kix.targetDownExpr { selector = sel; };
            "for" = "10m";
            severity = "critical";
            summary = "The MariaDB operator is down.";
            description = "No replica of the MariaDB operator ${ns}/${name} has answered a scrape for 10 minutes. Running MariaDB servers keep serving. If a primary fails now, no replica takes over, and a primary that restarts can stay read-only. No scheduled backup starts. Check the Deployment ${name} in ${ns}.";
          };
          MariaDBOperatorReconcileErrors = kix.reconcileErrorsAlert {
            selector = sel;
            operator = "MariaDB operator ${ns}/${name}";
            summary = "The MariaDB operator fails to reconcile its resources.";
            impact = "the resources handled by that controller may not match their specs";
            nextStep = "Check the controller's logs for the failing resource and error.";
          };
        };
      } args
    )
    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      let
        sel = ''namespace="${ns}",service="${webhookServiceName}"'';
      in
      kix.monitor {
        name = webhookServiceName;
        service = "webhookService";
        monitorPart = "webhookMonitor";
        rulesPart = "webhookAlerts";
        alerts.MariaDBOperatorWebhookDown = {
          expr = kix.targetDownExpr { selector = sel; };
          "for" = "10m";
          severity = "warning";
          summary = "The MariaDB operator's admission webhook is down.";
          description = "No replica of the Deployment ${webhookServiceName} in ${ns} has answered a scrape for 10 minutes. The API server refuses every change to a MariaDB, Database, User, Grant, or PhysicalBackup until it answers, and a failover needs such a change. Check the Deployment's pods.";
        };
      } args
    )
    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      let
        sel = ''namespace="${ns}",service="${certControllerMetricsServiceName}"'';
      in
      kix.monitor {
        name = "${name}-cert-controller";
        service = "certControllerMetricsService";
        monitorPart = "certControllerMonitor";
        rulesPart = "certControllerAlerts";
        alerts.MariaDBOperatorCertificateErrors = kix.reconcileErrorsAlert {
          selector = sel;
          operator = "cert-controller ${ns}/${name}-cert-controller";
          summary = "The MariaDB operator fails to renew its webhook certificate.";
          impact = "the webhook's certificate may expire, and the API server then refuses every change to a MariaDB object";
          nextStep = "Check the cert-controller's logs for the error.";
        };
      } args
    )
  ];
}
