# clusters/test-datadog-agent.nix: the Datadog Operator and a DatadogAgent
# under Cilium default-deny, with every option datadog-agent has turned on.
#
# - `datadog-operator` runs the operator for the `datadog` namespace.
# - `datadog` writes a DatadogAgent with logs, APM, and DogStatsD on,
#   tolerates every NoSchedule taint, and runs its node agents at the
#   `datadog-node-agent` priority.
# - `datadog-api-key` and `datadog-cluster-agent-token` are placeholder
#   Secrets, so the agents start but Datadog refuses what they send.
# - `sender` is a stand-in application in namespace `app`: a Job that sends
#   one DogStatsD packet to `out.dogstatsdHost` and one empty trace payload
#   to `out.traceUrl`, so the caller policy Kix derives from those outputs
#   runs on kind. The Job fails when the trace-agent does not answer; UDP
#   gives no answer, so the DogStatsD packet shows only in the agent's
#   `agent status` (DogStatsD packets received).
#
# Build:  kix build datadog-agent
# Kind:   scripts/kind-for-test.sh datadog-agent

{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

let
  senderPackage =
    { scope, kix, ... }:
    {
      meta = {
        description = "Sends one DogStatsD packet and one trace payload to a datadog-agent instance";
        owner = "app-team";
      };

      options.image = kix.options.image {
        repository = "docker.io/library/busybox";
        tag = "1.38.0";
        digest = "sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4";
      };

      build =
        {
          self,
          config,
          datadogAgent,
          ...
        }:
        {
          job = scope.mkJob {
            name = scope.instanceName;
            spec = {
              backoffLimit = 3;
              template.metadata.labels = scope.selectorLabels;
              template.spec = {
                restartPolicy = "Never";
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = 65534;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  {
                    name = "send";
                    image = kix.image.ref config.image;
                    env = [
                      {
                        name = "DOGSTATSD_HOST";
                        value = datadogAgent.out.dogstatsdHost;
                      }
                      {
                        name = "DOGSTATSD_PORT";
                        value = toString datadogAgent.out.dogstatsdPort;
                      }
                      {
                        name = "TRACE_URL";
                        value = datadogAgent.out.traceUrl;
                      }
                    ];
                    command = [
                      "sh"
                      "-ec"
                      ''
                        echo -n "kix.test.sender:1|c" | nc -u -w 1 "$DOGSTATSD_HOST" "$DOGSTATSD_PORT"
                        wget -q -O - --header "Content-Type: application/json" --post-data "[]" "$TRACE_URL/v0.4/traces"
                      ''
                    ];
                    resources = {
                      requests = {
                        cpu = "10m";
                        memory = "16Mi";
                      };
                      limits = {
                        cpu = "100m";
                        memory = "32Mi";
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
          };
          root = self.job;
        };
    };
in
kix.buildCluster {
  name = "test-datadog-agent";
  modules = [
    (approvals.datadog-agent {
      namespace = "datadog";
      name = "datadog";
    })
    (approvals.cilium { })
    kix.flavors.kind
    (
      { ref, ... }:
      {
        availablePackages = packages;
        networkPolicy.enable = true;

        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;

        instances.datadog = {
          datadog-operator.package = packages.experimental.datadog-operator;

          datadog-node-agent = {
            package = packages.priority-class;
            config.value = 1000000;
          };

          # Test values only. Neither is a real credential.
          datadog-api-key = {
            package = packages.secret;
            aliases = [ "apiKey" ];
            config.stringData.api-key = "00000000000000000000000000000000";
          };
          datadog-cluster-agent-token = {
            package = packages.secret;
            aliases = [ "clusterAgentToken" ];
            config.stringData.token = "test-cluster-agent-token-0123456789abcdef";
          };

          datadog = {
            package = packages.experimental.datadog-agent;
            deps.priorityClass = ref.datadog.datadog-node-agent;
            config = {
              site = "datadoghq.eu";
              clusterName = "test-datadog-agent";
              tags = [ "env:test" ];
              logs.enabled = true;
              apm.enabled = true;
              dogstatsd.enabled = true;
              tolerations = [
                {
                  operator = "Exists";
                  effect = "NoSchedule";
                }
              ];
              # kind's kubelets serve a self-signed certificate.
              extraSpec.global.kubelet.tlsVerify = false;
            };
          };
        };

        # The sender finds the instance by its `datadogAgent` alias.
        instances.app.sender.package = senderPackage;
      }
    )
  ];
}
