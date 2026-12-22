# clusters/test-karpenter.nix: Karpenter on the eks flavor, with the
# network policy of the Amazon VPC CNI and monitoring.
#
# - `kube-system/karpenter` acts as an IAM role through IRSA, reads an
#   interruption queue, and tags what it creates.
# - `kube-system/general` is a node pool with the package's defaults.
# - `kube-system/batch` is a second pool with Spot instances, a taint, its
#   own tags, and a disruption budget.
# - `jobs/worker` runs only on the `batch` pool, through
#   `out.nodeSelector`, so it waits for that pool.
#
# The addresses and names are examples.
#
# Build:   kix check karpenter
{ kix, packages }:

let
  approvals = import ./approvals.nix;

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
                  tolerations = [
                    {
                      key = "example.com/batch";
                      operator = "Exists";
                    }
                  ];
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
                          cpu = "10m";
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
in
kix.buildCluster {
  name = "karpenter";
  specialArgs = { inherit packages kix; };
  modules = [
    (approvals.node-exporter {
      namespace = "monitoring-system";
      name = "node-exporter";
    })
    kix.flavors.eks
    kix.modules.experimental.monitoring

    (
      { ref, ... }:
      {
        cluster.availability.default = "zone";
        cluster.capabilities.availabilityZones = [
          "eu-central-1a"
          "eu-central-1b"
          "eu-central-1c"
        ];
        # region:karpenter
        cluster.capabilities.nodeAutoscaling = true;

        instances.kube-system.karpenter = {
          package = packages.experimental.karpenter;
          deps.controllerIdentity = kix.cloudIdentity.aws {
            roleArn = "arn:aws:iam::111122223333:role/karpenter-controller";
          };
          config = {
            clusterName = "my-cluster";
            region = "eu-central-1";
            nodeRoles = [ "karpenter-node" ];
            interruptionQueue = "my-cluster-karpenter";
            tags.team = "platform";
          };
        };

        instances.kube-system.general = {
          package = packages.experimental.karpenter-node-pool;
          config = {
            nodeClass.amiSelectorTerms = [ { alias = "al2023@v20261209"; } ];
            nodePool.limits.cpu = "100";
          };
        };
        # endregion:karpenter

        instances.kube-system.batch = {
          package = packages.experimental.karpenter-node-pool;
          config = {
            nodeClass = {
              amiSelectorTerms = [ { alias = "bottlerocket@v1.49.0"; } ];
              tags.workload = "batch";
            };
            nodePool = {
              limits.memory = "256Gi";
              disruption.budgets = [ { nodes = "1"; } ];
              template.spec = {
                requirements = [
                  {
                    key = "karpenter.sh/capacity-type";
                    operator = "In";
                    values = [
                      "spot"
                      "on-demand"
                    ];
                  }
                ];
                taints = [
                  {
                    key = "example.com/batch";
                    effect = "NoSchedule";
                  }
                ];
                expireAfter = "168h";
                terminationGracePeriod = "1h";
              };
            };
          };
        };

        instances.jobs.worker = {
          package = worker;
          deps.nodePool = ref.kube-system.batch;
          availability = "none";
        };

        networkPolicy.enable = true;
        cluster.flavor.eks.networkPolicy = "vpc-cni";
        cluster.network = {
          serviceCidr = "10.100.0.0/16";
          nodeCidrs = [ "192.168.0.0/16" ];
          apiServer.sources = [ { cidr = "192.168.0.0/16"; } ];
        };

        monitoring.enabled = true;
        # Test values only.
        instances.monitoring-system.grafana-admin = {
          package = packages.secret;
          aliases = [ "grafanaAdmin" ];
          config.stringData = {
            admin-user = "admin";
            admin-password = "test-only";
          };
        };

        instances.storage.gp3.package = kix.mkImport {
          kind = "StorageClass";
          apiVersion = "storage.k8s.io/v1";
          roles = [ "storageClasses" ];
          out = {
            name = "gp3";
            storageClassName = "gp3";
          };
        };
      }
    )
  ];
}
