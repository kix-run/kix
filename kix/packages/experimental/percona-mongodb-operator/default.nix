# percona-mongodb-operator: the Percona Operator for MongoDB, which runs MongoDB
# replica sets declared as psmdb.percona.com PerconaServerMongoDB resources, and
# takes and restores their backups with Percona Backup for MongoDB.
#
# The package applies the operator's four CustomResourceDefinitions (crds/),
# its ClusterRole (rbac/), a ServiceAccount, and the operator Deployment, all
# from the same release. The operator watches every namespace. It has no
# admission webhook in this release: cmd/manager/main.go configures a
# webhook server and registers no handler on it.
#
# Dependencies:
#   prometheus (optional)  a metrics Service and ServiceMonitor for the
#                          operator's metrics (TCP 8080) while
#                          `metrics.enabled`.
#
# Minimal instance:
#
#   instances.percona-mongodb-system.percona-mongodb-operator = {
#     package = packages.experimental.percona-mongodb-operator;
#   };
#
# A cluster runs one instance (`conflictsWith`): the definitions are
# cluster-wide, and two operators that watch every namespace would both
# reconcile each PerconaServerMongoDB.
#
# Phoning home: Percona's operator reports usage and looks up versions at
# check.percona.com. The package sets DISABLE_TELEMETRY, and
# percona-mongodb-cluster turns off the version lookup, so nothing is sent.
#
# Network policy: the operator needs the API server, through which it also
# runs commands in MongoDB pods (`pods/exec`). percona-mongodb-cluster allows
# its traffic to the MongoDB pods and to a backup store.
#
# `out`:
#   out.crds.PerconaServerMongoDB, out.crds.PerconaServerMongoDBBackup,
#   out.crds.PerconaServerMongoDBRestore,
#   out.crds.PerconaServerMongoDBClusterSync
#                             the CRD handles for scope.mkCR. Use the
#                             percona-mongodb-cluster package rather than
#                             building a PerconaServerMongoDB directly.
#   out.operandSelectors.cluster crName
#   out.operandSelectors.replset crName rsName
#                             the labels of the pods of a
#                             PerconaServerMongoDB, and of the `mongod` pods
#                             of one of its replica sets. Arbiter, non-voting,
#                             hidden, and search pods have other labels.
#   out.podSelector           the operator pods' labels.
#   out.release               the operator release, which `spec.crVersion` of a
#                             PerconaServerMongoDB must name.
#   out.version               the operator version `image.tag` names.
#
# Replicas: one at availability none and pod, two from node up. The replicas
# elect a leader.
#
# Alerts: with a prometheus dependency and `metrics.enabled`, a
# PrometheusRule `<instance>-alerts` selects the metrics Service's series.
#   PerconaMongoDBOperatorDown (warning)
#                             no operator replica answers a scrape. Running
#                             replica sets keep serving; changes, scheduled
#                             backups, and password rotations stop.
#   PerconaMongoDBOperatorReconcileErrors (warning)
#                             reconciles fail.
#
# Escape hatches: `env` (operator variables such as LOG_LEVEL or
# MAX_CONCURRENT_RECONCILES) and the instance's `partsOverlays`.
#
# Limits: the metrics endpoint is plain HTTP, as upstream ships it. The
# ClusterRole, taken from upstream as it is, lets the operator write Secrets,
# create pods, and run commands in pods in every namespace, so whoever controls
# the operator pod controls the cluster. A restore reports `error` when the
# operator looks at it again after its backup was deleted, even when the
# restore had succeeded, so take a PerconaServerMongoDBRestore out of the
# cluster definition once it is `ready`.
#
# Moving to another release: set `release` and the digest of `image` (`crane
# digest docker.io/percona/percona-server-mongodb-operator:<release>`), move
# the tag in crds/sources.txt and rbac/sources.txt, run
# `uv run scripts/vendor-crds.py percona-mongodb-operator`, compare the
# Deployment with deploy/cw-operator.yaml, and in percona-mongodb-cluster update
# the operand images from the release notes and check each field it writes
# against the new definition.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  # meta.version, the default image.tag, and the tag in crds/sources.txt and
  # rbac/sources.txt.
  release = "1.24.0";

  name = scope.instanceName;
  ns = scope.namespaceName;

  group = "psmdb.percona.com";
  readJSON = file: builtins.fromJSON (builtins.readFile file);
  crdSpec = plural: (readJSON (./crds + "/${plural}.${group}.json")).spec;

  # The metrics Service, whose name the alerts select on.
  metricsServiceName = "${name}-metrics";

  metricsPort = 8080;
  healthPort = 8081;

  # The labels the operator puts on every pod it runs for a
  # PerconaServerMongoDB, and on the ordinary members of one of its replica
  # sets (pkg/naming/labels.go upstream).
  operandSelectors = {
    cluster = crName: {
      "app.kubernetes.io/name" = "percona-server-mongodb";
      "app.kubernetes.io/instance" = crName;
    };
    replset =
      crName: rsName:
      operandSelectors.cluster crName
      // {
        "app.kubernetes.io/replset" = rsName;
        "app.kubernetes.io/component" = "mongod";
      };
  };
in
{
  meta = {
    version = release;
    description = "Percona Operator for MongoDB: runs MongoDB replica sets declared as PerconaServerMongoDB resources";
    owner = "platform";
    defaultAliases = [ "perconaMongodbOperator" ];
    conflictsWith = [
      {
        key = "cluster:perconaMongodbOperator";
        reason = "each Percona Operator for MongoDB watches every namespace, so two would reconcile the same databases";
      }
    ];
    annotationDomains = [ "percona.com" ];
    k8s.supported = {
      minVersion = "1.34";
      maxVersion = "1.37";
      source = "the system requirements of Percona Operator for MongoDB 1.24.0 (docs.percona.com/percona-operator-for-mongodb/System-Requirements.html)";
    };
  };

  assertions =
    { config, ... }:
    [
      (kix.image.checkRelease {
        inherit (config) image;
        inherit release;
        reason = "the CRDs in kix/packages/experimental/percona-mongodb-operator/crds and the ClusterRole in its rbac directory come from Percona Operator for MongoDB ${release}";
        fix = "To update this package to another version, follow the instructions at the top of kix/packages/experimental/percona-mongodb-operator/default.nix.";
      })
    ];

  options = {
    image = kix.options.image {
      repository = "docker.io/percona/percona-server-mongodb-operator";
      tag = release;
      digest = "sha256:3175d33bdf68922a694947cf200180fe99b329361255a7553c78ede9c9654af3";
      description = "Operator image. Its major.minor must be the package's release. The operator also copies its entrypoint scripts from this image into every MongoDB pod.";
    };

    # Upstream's manifest sets no requests or limits.
    resources = kix.options.resources {
      requests = {
        cpu = "100m";
        memory = "128Mi";
      };
      limits = {
        cpu = "1";
        memory = "512Mi";
      };
    };

    metrics = kix.options.monitor;

    env = kix.options.env // {
      description = "Extra operator environment variables, such as LOG_LEVEL or MAX_CONCURRENT_RECONCILES. A value is a string, a `fieldRef` source, or a `secretKeyRef` source naming a Secret managed outside Kix with `kix.untrackedRef`. The variables the package sets or refuses fail with the reason.";
    };
  };

  build = [
    (
      {
        self,
        config,
        prometheus ? null,
        ...
      }:
      let
        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            defaults = {
              LOG_STRUCTURED = "true";
              LOG_LEVEL = "INFO";
              # The intervals upstream's manifest sets.
              RECONCILE_INTERVAL = "5s";
              BACKUP_RECONCILE_INTERVAL = "5s";
              RESTORE_RECONCILE_INTERVAL = "5s";
              MAX_CONCURRENT_RECONCILES = "1";
            };
            owned = [
              {
                # pkg/controller/perconaservermongodb/psmdb_controller.go
                # upstream.
                names = [ "HOSTNAME" ];
                reason = "the operator finds its own pod, and from it the image to copy into MongoDB pods, by this name, which Kubernetes sets.";
              }
              {
                vars.WATCH_NAMESPACE = "";
                from = "this package, which has the operator watch every namespace";
                fix = "Remove it. The ClusterRole is cluster-wide, and a cluster runs one Percona Operator for MongoDB.";
              }
              {
                vars.DISABLE_TELEMETRY = "true";
                from = "this package, which turns off the operator's usage reports to Percona";
                fix = "Remove it.";
              }
            ];
          } config.env
        );

        subjects = [
          {
            kind = "ServiceAccount";
            name = self.serviceAccount.out.name;
            namespace = ns;
          }
        ];

        podLabels = scope.selectorLabels;

        probe = path: {
          httpGet = {
            inherit path;
            port = healthPort;
          };
          periodSeconds = 10;
          failureThreshold = 3;
        };
      in
      {
        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
        };

        clusterRole = scope.rbac.mkClusterRoleSet scope {
          inherit subjects;
          roles.${name} = (scope.rbac.vendored ./rbac/clusterrole-percona-server-mongodb-operator.json).rules;
        };

        crds = {
          perconaServerMongoDBs = scope.mkCRD {
            spec = crdSpec "perconaservermongodbs";
            controller = self.deployment;
            # Deleting the resource keeps the volume claims unless it has the
            # percona.com/delete-psmdb-pvc finalizer. A renamed one still
            # starts with empty volumes, so every one counts as holding data.
            holdsData = true;
            # The operator sets `ready` once every member is ready, the backup
            # agents answer, and no rolling update is in progress
            # (pkg/controller/perconaservermongodb/status.go). `error` is no
            # failure to stop at, because the operator retries after it.
            # status.conditions keeps old entries, so it cannot say the same.
            readiness = {
              path = "/status/state";
              equals = "ready";
            };
            # The pods read and write the backup stores the resource names.
            factBehavior = {
              endpoint = "terminate";
              podSelector = cr: operandSelectors.cluster cr.metadata.name;
            };
            # Count each replica set's data-bearing pods with their mongod and
            # backup-agent containers, one claim per pod, and the headless
            # Service.
            usesAtLeast =
              cr:
              let
                spec = cr.spec or { };
                ofReplset =
                  rs:
                  let
                    size = rs.size or 0;
                    storage = rs.volumeSpec.persistentVolumeClaim.resources.requests.storage or null;
                  in
                  [
                    (kix.usage.times size (
                      kix.usage.ofPod (
                        [ { resources = rs.resources or { }; } ]
                        ++ lib.optional (spec.backup.enabled or false) { resources = spec.backup.resources or { }; }
                      )
                    ))
                    { services = 1; }
                  ]
                  ++ lib.optional (storage != null) (
                    kix.usage.times size {
                      persistentvolumeclaims = 1;
                      "requests.storage" = storage;
                    }
                  );
              in
              kix.usage.add (lib.concatMap ofReplset (spec.replsets or [ ]));
          };
          perconaServerMongoDBBackups = scope.mkCRD {
            spec = crdSpec "perconaservermongodbbackups";
            controller = self.deployment;
            usesAtLeast = _: { };
            # This finalizer has the operator delete the backup's files from
            # the store when the resource goes.
            holdsData = cr: builtins.elem "percona.com/delete-backup" (cr.metadata.finalizers or [ ]);
            readiness = {
              path = "/status/state";
              equals = "ready";
              # A backup in either state is never retried
              # (pkg/controller/perconaservermongodbbackup).
              failed = [
                {
                  path = "/status/state";
                  equals = "error";
                }
                {
                  path = "/status/state";
                  equals = "canceled";
                }
              ];
              # The status has no generation.
              observedGeneration = false;
            };
          };
          perconaServerMongoDBRestores = scope.mkCRD {
            spec = crdSpec "perconaservermongodbrestores";
            controller = self.deployment;
            usesAtLeast = _: { };
            # A restore record. The data is in the replica set and the store.
            holdsData = false;
            readiness = {
              path = "/status/state";
              equals = "ready";
              # The controller does nothing more with a restore in this state
              # (pkg/controller/perconaservermongodbrestore/psmdb_restore_controller.go).
              failed = [
                {
                  path = "/status/state";
                  equals = "error";
                }
              ];
              # The status has no generation.
              observedGeneration = false;
            };
          };
          perconaServerMongoDBClusterSyncs = scope.mkCRD {
            spec = crdSpec "perconaservermongodbclustersyncs";
            controller = self.deployment;
            # A replication job between two clusters, which hold the data.
            holdsData = false;
            # No readiness: `running`, `paused`, and `finalized` are all states
            # a healthy job stays in, and a readiness rule takes one.
          };
        };

        metricsService =
          if config.metrics.enabled && prometheus != null then
            self.deployment
            |> kix.service.fromWorkload {
              name = metricsServiceName;
              labels."app.kubernetes.io/component" = "metrics";
              ports = [
                {
                  name = "metrics";
                  port = metricsPort;
                  targetPort = "metrics";
                  protocol = "TCP";
                }
              ];
            }
            |> scope.mkResource
          else
            null;

        # The operator writes each replica set's client certificate here
        # before it connects (pkg/psmdb/backup/pbm.go upstream).
        tmpMount = kix.mount.emptyDir {
          name = "tmp";
          mountPath = "/tmp";
          sizeLimit = "16Mi";
        };

        deployment =
          {
            inherit name;
            requires = builtins.attrValues self.crds ++ builtins.attrValues self.clusterRole;
            spec = {
              replicas = kix.availability.pick availability {
                none = 1;
                pod = 1;
                node = 2;
                zone = 2;
              };
              selector.matchLabels = podLabels;
              template = {
                metadata.labels = podLabels;
                spec = {
                  serviceAccount = self.serviceAccount;
                  enableServiceLinks = false;
                  terminationGracePeriodSeconds = 30;
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 2;
                    runAsGroup = 2;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    (
                      {
                        name = "operator";
                        image = kix.image.ref config.image;
                        command = [ "percona-server-mongodb-operator" ];
                        inherit env;
                        ports = [
                          (kix.port "metrics" metricsPort)
                          (kix.port "health" healthPort)
                        ];
                        livenessProbe = probe "/healthz";
                        readinessProbe = probe "/readyz";
                        resources = config.resources;
                        securityContext = {
                          allowPrivilegeEscalation = false;
                          capabilities.drop = [ "ALL" ];
                          readOnlyRootFilesystem = true;
                        };
                      }
                      // lib.optionalAttrs (config.image.pullPolicy != null) {
                        imagePullPolicy = config.image.pullPolicy;
                      }
                    )
                  ];
                };
              };
            };
          }
          |> kix.withMounts [ self.tmpMount ]
          |> scope.mkDeployment;

        root = {
          resource = self.deployment;
          requires = builtins.filter (r: r != null) [ self.metricsService ];
          out = {
            crds = {
              PerconaServerMongoDB = self.crds.perconaServerMongoDBs;
              PerconaServerMongoDBBackup = self.crds.perconaServerMongoDBBackups;
              PerconaServerMongoDBRestore = self.crds.perconaServerMongoDBRestores;
              PerconaServerMongoDBClusterSync = self.crds.perconaServerMongoDBClusterSyncs;
            };
            inherit operandSelectors release;
            version = kix.image.version config.image;
            podSelector = self.deployment.out.selector;
          };
        };
      }
    )

    # DI passes a build function only the arguments its formals name, so
    # the wrapper names every argument kix.monitor reads.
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
        operator = "Percona Operator for MongoDB ${ns}/${name}";
      in
      kix.monitor {
        service = "metricsService";
        alerts = {
          PerconaMongoDBOperatorDown = {
            expr = "sum by (namespace, service) (up{${sel}}) == 0 or absent(up{${sel}})";
            "for" = "10m";
            severity = "warning";
            summary = "The Percona Operator for MongoDB is down.";
            description = "No replica of the ${operator} has answered a scrape for 10 minutes. Running MongoDB replica sets keep serving, but scheduled backups do not start, and changes to PerconaServerMongoDB resources and database passwords are not applied. Check the operator Deployment in ${ns}.";
          };
          PerconaMongoDBOperatorReconcileErrors = kix.reconcileErrorsAlert {
            selector = sel;
            inherit operator;
            summary = "The Percona Operator for MongoDB fails to reconcile MongoDB clusters.";
            impact = "a MongoDB replica set, its users, or its backups may not match its PerconaServerMongoDB resource";
            nextStep = "Check the operator logs and status.message of each PerconaServerMongoDB for the error.";
          };
        };
      } args
    )
  ];
}
