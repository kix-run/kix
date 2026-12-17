# Tests for the one pod-workload pipeline behind every workload builder
# (`podWorkload` in `scope/builders.nix`). Each kind runs the same pod
# checks unless a check cannot apply to it, a workload interceptor's
# `podSpec` lands in the kind's own pod spec, and `core/pod-spec.nix`
# `references` is the one reader of the objects a pod spec names.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };
  podSpecLib = import ../../core/pod-spec.nix { inherit lib; };

  container = {
    name = "main";
    image = "example/task:1";
  };

  # A probe that names a port the container does not declare.
  probing = container // {
    livenessProbe.httpGet = {
      path = "/";
      port = "http";
    };
  };

  # Return a package whose one workload is what `mk scope` builds.
  packageOf = mk: {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        task = mk scope;
        root = self.task;
      };
  };

  clusterOf = extra: package: mkCluster ([ { instances.apps.shop.package = package; } ] ++ extra);

  job =
    spec: scope:
    scope.mkJob {
      name = "task";
      inherit spec;
    };

  cronJob =
    podSpec: scope:
    scope.mkCronJob {
      name = "task";
      spec = {
        schedule = "0 * * * *";
        jobTemplate.spec.template.spec = podSpec;
      };
    };

  # Return the error records of the named-port refusal that carries `id`.
  namedPortsRecords =
    id:
    let
      result =
        ((helpers.loadCaughtFull ../../scope/validators.nix { inherit lib; }).mkValidators {
          namespaceName = "apps";
          fail = (helpers.caught ../../core/error.nix { inherit lib; }).failFor {
            instance = "apps/shop";
          };
          capabilities = { };
        }).checkNamedPorts
          { inherit id; }
          { containers = [ probing ]; };
    in
    if result ? thrown then helpers.records result.thrown else [ ];
in
{
  # A Job whose template label gives a selector key another value is
  # refused, as on a Deployment. Kubernetes would reject the Job.
  pod-workload-pipeline-job-selector-conflict-refused =
    evalFails (
      clusterOf [ ] (
        packageOf (job {
          manualSelector = true;
          selector.matchLabels.app = "task";
          template = {
            metadata.labels.app = "other";
            spec = {
              restartPolicy = "Never";
              containers = [ container ];
            };
          };
        })
      )
    )
    || throw "a Job whose template label conflicts with its selector built";

  # A probe in a Job or a CronJob that names an undeclared port is refused.
  pod-workload-pipeline-job-and-cronjob-check-named-ports =
    evalFails (
      clusterOf [ ] (
        packageOf (job {
          template = {
            metadata.labels.app = "task";
            spec = {
              restartPolicy = "Never";
              containers = [ probing ];
            };
          };
        })
      )
    )
    && evalFails (
      clusterOf [ ] (
        packageOf (cronJob {
          restartPolicy = "Never";
          containers = [ probing ];
        })
      )
    )
    || throw "a Job or CronJob probing an undeclared named port built";

  # The refusal names the change that added the check to Jobs and CronJobs.
  pod-workload-pipeline-named-ports-id =
    let
      records = namedPortsRecords "K1147";
    in
    (
      map (r: r.id or null) records == [ "K1147" ]
      && lib.hasInfix "named port \"http\"" (builtins.head records).message
    )
    || throw "named-port refusal: ${builtins.toJSON records}";

  # A workload interceptor's `podSpec` lands in a CronJob's pod spec under
  # `spec.jobTemplate`, and the CronJob gets no `spec.template`.
  pod-workload-pipeline-cronjob-interceptor-pod-spec =
    let
      cron = byName "task" (
        ofKind "CronJob" (
          manifests (
            clusterOf
              [
                {
                  hooks.workloadInterceptors.tolerate = ctx: {
                    podSpec = lib.optionalAttrs (ctx.workloadKind == "CronJob") {
                      tolerations = [ { operator = "Exists"; } ];
                    };
                  };
                }
              ]
              (
                packageOf (cronJob {
                  restartPolicy = "Never";
                  containers = [ container ];
                })
              )
          )
        )
      );
    in
    (
      cron.spec.jobTemplate.spec.template.spec.tolerations == [ { operator = "Exists"; } ]
      && !(cron.spec ? template)
    )
    || throw "CronJob spec: ${builtins.toJSON cron.spec}";

  # A plain-string Secret name in a projected volume is refused like one in
  # any other volume.
  pod-workload-pipeline-projected-plain-string-refused =
    evalFails (
      clusterOf [ ] (
        packageOf (
          scope:
          scope.mkDeployment {
            name = "task";
            spec = {
              selector.matchLabels = scope.selectorLabels;
              template.spec = {
                containers = [ container ];
                volumes = [
                  {
                    name = "creds";
                    projected.sources = [ { secret.name = "plain"; } ];
                  }
                ];
              };
            };
          }
        )
      )
    )
    || throw "a projected volume naming a plain-string Secret built";

  # A chart Deployment whose selector its template labels do not carry is
  # refused. Kubernetes would reject it.
  pod-workload-pipeline-chart-selector-without-labels-refused =
    evalFails (
      clusterOf [ ] (
        packageOf (
          scope:
          scope.mkHelmWorkload {
            apiVersion = "apps/v1";
            kind = "Deployment";
            name = "task";
            spec = {
              selector.matchLabels.app = "task";
              template.spec.containers = [ container ];
            };
          }
        )
      )
    )
    || throw "a chart Deployment without template labels built";

  # A chart Job with neither a selector nor template labels builds, because
  # Kubernetes generates its selector and nothing reads it without network
  # policy. So does one whose selector has only `matchExpressions`.
  pod-workload-pipeline-chart-job-without-selector-builds =
    let
      chartJob =
        spec:
        clusterOf [ ] (
          packageOf (
            scope:
            scope.mkHelmWorkload {
              apiVersion = "batch/v1";
              kind = "Job";
              name = "task";
              inherit spec;
            }
          )
        );
      template.spec = {
        restartPolicy = "Never";
        containers = [ container ];
      };
    in
    (
      !(evalFails (chartJob {
        inherit template;
      }))
      && !(evalFails (chartJob {
        inherit template;
        selector.matchExpressions = [ ];
      }))
    )
    || throw "a chart Job without a selector or template labels failed to build";

  # `references` lists every object a pod spec names, with where it sits.
  pod-workload-pipeline-references =
    let
      refs = podSpecLib.references {
        serviceAccountName = "runner";
        imagePullSecrets = [ { name = "pull"; } ];
        containers = [
          {
            name = "main";
            envFrom = [ { configMapRef.name = "env"; } ];
          }
        ];
        volumes = [
          {
            name = "data";
            persistentVolumeClaim.claimName = "data";
          }
          {
            name = "creds";
            projected.sources = [ { secret.name = "token"; } ];
          }
        ];
      };
      brief = map (r: "${r.source}:${r.kind}/${r.name}:${lib.boolToString r.optional}") refs;
    in
    brief == [
      "envFrom:ConfigMap/env:false"
      "projected:Secret/token:false"
      "imagePullSecrets:Secret/pull:true"
      "volume:PersistentVolumeClaim/data:false"
      "serviceAccountName:ServiceAccount/runner:false"
    ]
    || throw "references: ${builtins.toJSON brief}";
}
