# clusters/volume-probe.nix: pods that write to a volume and read it back,
# for test clusters of storage packages. The volume is the `storage`
# dependency.
#
# With `shared = false` a Job writes a file, reads it back, and compares it.
# With `shared = true` two pods on two nodes each write a file to the same
# volume, and a pod is Ready only while it sees the files of both. The
# rollout therefore proves that both nodes read and write one volume.
#
#   probe.package = import ./volume-probe.nix { shared = true; };

{ shared }:

{
  scope,
  kix,
  ...
}:

let
  name = scope.instanceName;
  image = kix.image.ref kix.healthCheck.runtimes.python.image;
  podSpec = {
    automountServiceAccountToken = false;
    securityContext = {
      runAsNonRoot = true;
      runAsUser = 65534;
      runAsGroup = 65534;
      fsGroup = 65534;
      seccompProfile.type = "RuntimeDefault";
    };
  };
  container = {
    name = "probe";
    inherit image;
    resources = {
      requests = {
        cpu = "10m";
        memory = "32Mi";
      };
      limits.memory = "64Mi";
    };
    securityContext = {
      allowPrivilegeEscalation = false;
      capabilities.drop = [ "ALL" ];
      readOnlyRootFilesystem = true;
    };
    volumeMounts = [
      {
        name = "data";
        mountPath = "/data";
      }
    ];
  };
  volumes = storage: [
    {
      name = "data";
      persistentVolumeClaim.claimName = storage.out.name;
    }
  ];
in
{
  meta = {
    description = "Pods that write to a volume and read it back";
    owner = "app-team";
  };

  build =
    { self, storage, ... }:
    {
      probe =
        if shared then
          scope.mkDeployment {
            inherit name;
            availability.max = "node";
            spec = {
              replicas = 2;
              selector.matchLabels = scope.selectorLabels;
              template.spec = podSpec // {
                volumes = volumes storage;
                terminationGracePeriodSeconds = 1;
                containers = [
                  (
                    container
                    // {
                      env = kix.mkEnvVars {
                        NODE_NAME.valueFrom.fieldRef.fieldPath = "spec.nodeName";
                      };
                      command = [
                        "/bin/sh"
                        "-c"
                        ''
                          while true; do
                            date +%s > "/data/$NODE_NAME"
                            sleep 5
                          done
                        ''
                      ];
                      readinessProbe = {
                        exec.command = [
                          "/bin/sh"
                          "-c"
                          ''test "$(find /data -maxdepth 1 -type f -mmin -1 | wc -l)" -ge 2''
                        ];
                        periodSeconds = 5;
                      };
                      livenessProbe = {
                        exec.command = [
                          "/bin/sh"
                          "-c"
                          ''test -n "$(find "/data/$NODE_NAME" -mmin -5)"''
                        ];
                        initialDelaySeconds = 60;
                        periodSeconds = 60;
                      };
                    }
                  )
                ];
              };
            };
          }
        else
          scope.mkJob {
            inherit name;
            labels = scope.selectorLabels;
            spec = {
              backoffLimit = 2;
              template.metadata.labels = scope.selectorLabels;
              template.spec = podSpec // {
                restartPolicy = "Never";
                volumes = volumes storage;
                containers = [
                  (
                    container
                    // {
                      command = [
                        "/bin/sh"
                        "-c"
                        ''
                          set -eu
                          head -c 16777216 /dev/urandom > /data/probe
                          sync
                          sha256sum /data/probe > /data/probe.sum
                          sha256sum -c /data/probe.sum
                        ''
                      ];
                    }
                  )
                ];
              };
            };
          };
      root = self.probe;
    };
}
