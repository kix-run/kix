# clusters/test-aws-load-balancer-controller.nix: the AWS Load Balancer
# Controller on the eks flavor, with the network policy of the Amazon VPC
# CNI, Gateway API, and monitoring.
#
# - `kube-system/aws-load-balancer-controller` acts as an IAM role through
#   IRSA and tags what it creates.
# - `edge/traefik` runs behind a Network Load Balancer and serves a Gateway,
#   through which `shop/web` is exposed.
# - `shop/direct` is exposed through an Ingress, so an Application Load
#   Balancer sends requests straight to its pods.
#
# The addresses and names are examples.
#
# Build:   kix check aws-load-balancer-controller
{ kix, packages }:

let
  approvals = import ./approvals.nix;

  web =
    { kix, ... }:
    {
      meta = {
        version = "1.0.0";
        description = "HTTP server exposed outside the cluster";
        owner = "app-team";
      };
      options.ingress = kix.options.ingress;
      build = [
        (
          { self, scope, ... }:
          {
            deployment = scope.mkDeployment {
              name = scope.instanceName;
              spec = {
                selector.matchLabels = scope.selectorLabels;
                template = {
                  metadata.labels = scope.selectorLabels;
                  spec = {
                    securityContext = {
                      runAsNonRoot = true;
                      runAsUser = 65532;
                      seccompProfile.type = "RuntimeDefault";
                    };
                    containers = [
                      {
                        name = "web";
                        image = "registry.k8s.io/e2e-test-images/agnhost:2.53";
                        args = [ "netexec" ];
                        ports = [ (kix.port "http" 8080) ];
                        livenessProbe.httpGet = {
                          path = "/healthz";
                          port = "http";
                        };
                        readinessProbe.httpGet = {
                          path = "/healthz";
                          port = "http";
                        };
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
                      }
                    ];
                  };
                };
              };
            };
            service =
              self.deployment |> kix.service.fromWorkload { name = scope.instanceName; } |> scope.mkResource;
            root = self.service;
          }
        )
        (kix.expose { service = "service"; })
      ];
    };
in
kix.buildCluster {
  name = "aws-load-balancer-controller";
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
        cluster.domain = "example.com";
        cluster.availability.default = "zone";
        cluster.capabilities.availabilityZones = [
          "eu-central-1a"
          "eu-central-1b"
          "eu-central-1c"
        ];

        # region:controller
        instances.cert-manager.cert-manager.package = packages.experimental.cert-manager;
        instances.gateway-system.gateway-api.package = packages.experimental.gateway-api;

        instances.kube-system.aws-load-balancer-controller = {
          package = packages.experimental.aws-load-balancer-controller;
          deps.controllerIdentity = kix.cloudIdentity.aws {
            roleArn = "arn:aws:iam::111122223333:role/load-balancer-controller";
          };
          config = {
            clusterName = "my-cluster";
            region = "eu-central-1";
            vpcId = "vpc-0123456789abcdef0";
            tags.team = "platform";
            ingressClass.params = {
              scheme = "internet-facing";
              group.name = "shared";
              certificateArn = [
                "arn:aws:acm:eu-central-1:111122223333:certificate/01234567-89ab-cdef-0123-456789abcdef"
              ];
            };
          };
        };
        # endregion:controller

        # region:traefik
        instances.edge.traefik = {
          package = packages.experimental.traefik;
          # One package of this cluster is exposed through an Ingress, so the
          # others name this Gateway themselves.
          aliases = [ ];
          config = {
            service = {
              spec = {
                type = "LoadBalancer";
                loadBalancerClass = "service.k8s.aws/nlb";
              };
              annotations = {
                "service.beta.kubernetes.io/aws-load-balancer-scheme" = "internet-facing";
                "service.beta.kubernetes.io/aws-load-balancer-attributes" =
                  "load_balancing.cross_zone.enabled=true";
              };
            };
            # A stopping pod accepts connections for 40 more seconds. Give one
            # flag for each listener; `http` is the listener's name.
            extraArgs = [ "--entryPoints.http.transport.lifeCycle.requestAcceptGraceTimeout=40s" ];
            terminationGracePeriodSeconds = 60;
          };
        };
        namespaces.edge.labels."elbv2.k8s.aws/pod-readiness-gate-inject" = "enabled";
        # endregion:traefik

        instances.shop.web = {
          package = web;
          deps.gateway = ref.edge.traefik;
        };

        # region:ingress
        instances.shop.direct = {
          package = web;
          deps.ingressNginx = ref.kube-system.aws-load-balancer-controller;
        };
        # endregion:ingress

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
