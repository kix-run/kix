# clusters/test-karpenter-upgrade.nix: Karpenter on kind against a stand-in
# for AWS, for testing a version change without an AWS account.
#
# - `kube-system/karpenter` talks to Moto, a mock of the AWS APIs, through
#   `AWS_ENDPOINT_URL`. The NodeRepair feature gate is on, because its
#   permissions change between releases.
# - `kube-system/general` is a node pool with the package's defaults.
# - `kube-system/frozen` has a disruption budget of zero without `reasons`.
# - `jobs/worker` runs only on `general`, so its pod starts once Karpenter has
#   launched an instance and the instance has joined as a node.
#
# test-karpenter-upgrade.aws.yaml runs what AWS would provide, in namespace
# `aws`: Moto with a subnet, a security group, an image, a node role, an EKS
# cluster, and a queue, a controller that adds a Node for each launched
# NodeClaim, and KWOK, which reports those nodes and their pods as running.
# Moto keeps its state in memory, so do not restart its pod during a test. It
# checks no IAM policy, and Karpenter's dry runs of EC2 calls are turned off
# because Moto does not support them.
#
# Kind:     scripts/kind-for-test.sh karpenter-upgrade
# Use:      `kubectl get nodeclaims,nodes` shows the instance for `worker`.
#           Scale `jobs/worker` to make Karpenter launch another one.

{ kix, packages }:

let
  worker =
    { scope, ... }:
    {
      meta = {
        version = "1.0.0";
        description = "Deployment that runs on one Karpenter node pool";
        owner = "app-team";
      };
      build =
        { self, nodePool, ... }:
        {
          deployment = scope.mkDeployment {
            name = "worker";
            spec = {
              selector.matchLabels = scope.selectorLabels;
              template = {
                metadata.labels = scope.selectorLabels;
                spec = {
                  nodeSelector = nodePool.out.nodeSelector;
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 65532;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    {
                      name = "worker";
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        capabilities.drop = [ "ALL" ];
                        readOnlyRootFilesystem = true;
                      };
                      image = "registry.k8s.io/pause:3.10";
                      resources = {
                        requests = {
                          cpu = "1500m";
                          memory = "16Mi";
                        };
                        limits.memory = "16Mi";
                      };
                    }
                  ];
                };
              };
            };
          };
          root = self.deployment;
        };
    };

  # The image that Moto holds. An `alias` would need SSM parameters under
  # /aws, which Moto does not let a client write.
  nodeClass = {
    amiFamily = "AL2023";
    amiSelectorTerms = [ { name = "karpenter-test"; } ];
  };
in
kix.buildCluster {
  name = "karpenter-upgrade";
  modules = [
    kix.flavors.kind

    (
      { ref, ... }:
      {
        cluster.availability.default = "none";
        cluster.capabilities.nodeAutoscaling = true;

        instances.kube-system.karpenter = {
          package = packages.experimental.karpenter;
          deps.controllerIdentity = kix.cloudIdentity.aws {
            roleArn = "arn:aws:iam::123456789012:role/karpenter-controller";
          };
          config = {
            clusterName = "karpenter-test";
            region = "eu-central-1";
            nodeRoles = [ "karpenter-node" ];
            interruptionQueue = "karpenter-test";
            env = {
              AWS_ENDPOINT_URL = "http://moto.aws:5000";
              # Moto accepts any key.
              AWS_ACCESS_KEY_ID = "test";
              AWS_SECRET_ACCESS_KEY = "test";
              DISABLE_DRY_RUN = "true";
              FEATURE_GATES = "NodeRepair=true";
            };
          };
        };

        instances.kube-system.general = {
          package = packages.experimental.karpenter-node-pool;
          config = {
            inherit nodeClass;
            nodePool.limits.cpu = "100";
          };
        };

        instances.kube-system.frozen = {
          package = packages.experimental.karpenter-node-pool;
          config = {
            inherit nodeClass;
            nodePool = {
              limits.cpu = "10";
              disruption.budgets = [ { nodes = "0"; } ];
            };
          };
        };

        instances.jobs.worker = {
          package = worker;
          deps.nodePool = ref.kube-system.general;
        };
      }
    )
  ];
}
