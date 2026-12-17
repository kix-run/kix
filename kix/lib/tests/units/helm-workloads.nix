# Tests for chart objects of the workload kinds that have no
# `spec.template`, or no `spec.selector`. `importChart` must send every kind
# with a typed scope builder to `scope.mkHelmWorkload`, because
# `scope.mkResource` refuses those kinds. The charts are stub renders.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  mkCluster,
  baseInstances,
  netpolOn,
  manifests,
  evalFails,
  ...
}:

let
  chart = "/nix/store/00000000000000000000000000000000-chart";

  container =
    probe:
    {
      name = "task";
      image = "busybox:1.36";
      ports = [
        {
          name = "http";
          containerPort = 8080;
        }
      ];
    }
    // probe;

  # Return a chart render with a CronJob and a Job. `labels` is the CronJob's
  # pod template labels, and `probe` is merged into its container.
  render =
    {
      labels ? {
        app = "backup";
      },
      probe ? { },
    }:
    [
      {
        apiVersion = "batch/v1";
        kind = "CronJob";
        metadata.name = "backup";
        spec = {
          schedule = "0 3 * * *";
          jobTemplate.spec.template = {
            metadata = lib.optionalAttrs (labels != null) { inherit labels; };
            spec = {
              restartPolicy = "OnFailure";
              containers = [ (container probe) ];
            };
          };
        };
      }
      {
        apiVersion = "batch/v1";
        kind = "Job";
        metadata.name = "migrate";
        spec.template = {
          metadata.labels.app = "migrate";
          spec = {
            restartPolicy = "Never";
            containers = [ (container { }) ];
          };
        };
      }
    ];

  clusterWith =
    renderArgs:
    let
      helm = import ../../helm.nix {
        inherit lib;
        readRender = _: render renderArgs;
      };
    in
    mkCluster [
      baseInstances
      netpolOn
      {
        instances.infra.chart.package = {
          meta.version = "test";
          build =
            { scope, ... }:
            let
              resources = helm.importChart {
                inherit chart scope;
                releaseName = "jobs";
              };
            in
            resources.mkParts { root = resources.get "CronJob" "backup"; };
        };
      }
    ];

  built = manifests (clusterWith { });
  policies = builtins.filter (m: m.kind == "CiliumNetworkPolicy") built;
  find = kind: name: lib.findFirst (m: m.kind == kind && m.metadata.name == name) null built;
in
{
  helm-workloads-cronjob-and-job-build =
    (find "CronJob" "backup" != null && find "Job" "migrate" != null)
    || throw "kinds: ${toString (map (m: m.kind) built)}";

  # Network policy selects the CronJob's pods by their template labels.
  helm-workloads-cronjob-gets-network-policy =
    builtins.any (p: (p.spec.endpointSelector.matchLabels or { }) == { app = "backup"; }) policies
    || throw "policies: ${builtins.toJSON (map (p: p.spec.endpointSelector or null) policies)}";

  # The pod validators read the CronJob's pod template under
  # `spec.jobTemplate`, so a probe naming an undeclared port fails the build.
  helm-workloads-cronjob-runs-pod-validators = evalFails (clusterWith {
    probe.readinessProbe.httpGet.port = "nope";
  });

  # A CronJob has no `spec.selector`, so its pod template labels are how
  # network policy finds its pods. A CronJob without them fails.
  helm-workloads-cronjob-needs-pod-labels = evalFails (clusterWith {
    labels = null;
  });
}
