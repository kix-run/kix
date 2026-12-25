# clusters/valkey-probe.nix: a client of a Valkey with Sentinel, for test
# clusters. It appends numbers to the list `log` without a pause, and asks
# Sentinel for the primary again after each error. scripts/kind-valkey.py
# restarts Valkey under it and looks for numbers Valkey confirmed and lost.
#
# It reads the password from its own `valkeyPassword` dependency, so it can run
# in another namespace than Valkey.
#
#   probe = {
#     package = import ./valkey-probe.nix;
#     deps.redis = ref.cache.sentinel;
#   };

{ scope, kix, ... }:
let
  contract = kix.contracts.redis;
  script = ''
    : >/tmp/confirmed
    : >/tmp/errors
    primary=
    n=0
    while true; do
      if [ -z "$primary" ]; then
        primary=$(env -u REDISCLI_AUTH timeout 2 valkey-cli -h "$HOST" -p "$SENTINEL_PORT" \
          SENTINEL GET-PRIMARY-ADDR-BY-NAME "$PRIMARY_SET" 2>/dev/null | head -n 1)
      fi
      n=$((n + 1))
      reply=$(timeout 3 valkey-cli -h "''${primary:-unknown}" -p "$PORT" RPUSH log "$n" 2>&1)
      case "$reply" in
      "" | *[!0-9]*)
        echo "$(date +%T) $n $primary $reply" >>/tmp/errors
        primary=
        sleep 0.2
        ;;
      *) echo "$n" >>/tmp/confirmed ;;
      esac
      sleep 0.02
    done
  '';
in
{
  meta = {
    description = "Client that writes to a Valkey with Sentinel and records what it confirmed";
    owner = "app-team";
  };
  deps.redis.assertions = contract.assertions;
  build =
    {
      self,
      redis,
      valkeyPassword,
      ...
    }:
    {
      files = scope.mkResource {
        apiVersion = "v1";
        kind = "ConfigMap";
        name = "${scope.instanceName}-files";
        data."probe.sh" = script;
      };
      deployment =
        {
          name = scope.instanceName;
          spec = {
            replicas = 1;
            selector.matchLabels = scope.selectorLabels;
            template.spec = {
              automountServiceAccountToken = false;
              enableServiceLinks = false;
              terminationGracePeriodSeconds = 1;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 999;
                runAsGroup = 999;
                seccompProfile.type = "RuntimeDefault";
              };
              containers = [
                {
                  name = "probe";
                  image = "docker.io/valkey/valkey:9.2.2@sha256:1789cb9924bde095461d6d1f4543deefa5929aaff7808a86f4b8f0f275a60b91";
                  command = [
                    "/bin/sh"
                    "/probe/probe.sh"
                  ];
                  env = kix.mkEnvVars {
                    HOST = redis.out.host;
                    PORT = redis.out.port;
                    SENTINEL_PORT = redis.out.sentinel.port;
                    PRIMARY_SET = redis.out.sentinel.primarySet;
                    REDISCLI_AUTH = valkeyPassword.out.keyRef "password";
                  };
                  resources = {
                    requests = {
                      cpu = "50m";
                      memory = "32Mi";
                    };
                    limits = {
                      cpu = "1";
                      memory = "128Mi";
                    };
                  };
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    capabilities.drop = [ "ALL" ];
                    readOnlyRootFilesystem = true;
                  };
                }
              ];
            };
          };
        }
        |> kix.withMounts [
          (kix.mount.configMap self.files {
            mountPath = "/probe";
            readOnly = true;
          })
          (kix.mount.emptyDir {
            name = "tmp";
            mountPath = "/tmp";
            sizeLimit = "64Mi";
          })
        ]
        |> scope.mkDeployment;
      root = self.deployment;
    };
}
