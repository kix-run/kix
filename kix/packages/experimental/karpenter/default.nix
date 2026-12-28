# karpenter: the Karpenter controller for Amazon EKS. It starts EC2
# instances for pods that fit on no node, and removes nodes that are no
# longer needed.
#
# Renders the controller Deployment with its ServiceAccount and roles, and
# the CustomResourceDefinitions (crds/, vendored from the release). It
# creates no nodes by itself: each instance of the karpenter-node-pool
# package describes one kind of node.
#
# Dependencies:
#   controllerIdentity     the IAM role the controller acts as
#                          (`kix.cloudIdentity.aws { roleArn = "..."; }`).
#   prometheus (optional)  a metrics Service, a ServiceMonitor, and alerts
#                          while `metrics.enabled`.
#
# Minimal instance:
#
#   cluster.capabilities.nodeAutoscaling = true;
#   instances.kube-system.karpenter = {
#     package = packages.experimental.karpenter;
#     deps.controllerIdentity = kix.cloudIdentity.aws {
#       roleArn = "arn:aws:iam::111122223333:role/karpenter-controller";
#     };
#     config = {
#       clusterName = "my-cluster";
#       region = "eu-central-1";
#       nodeRoles = [ "karpenter-node" ];
#     };
#   };
#
# IAM: `out.iamPolicies` holds the policies the role needs, from upstream's
# CloudFormation template (iam/) with this cluster's names filled in. Kix
# creates nothing in AWS. The how-to guide shows how to give them to
# Terraform. `nodeRoles` lists the only roles the controller may hand to an
# instance.
#
# Where it runs: never on a node it manages, because it would remove the
# node it runs on. The pod requires a node without the label
# karpenter.sh/nodepool, so the cluster needs an EKS managed node group (or
# a Fargate profile) with room for it. CoreDNS needs room there too: the
# controller resolves AWS endpoints through it, and cannot start a node for
# a CoreDNS that has none. Upstream recommends namespace kube-system, where
# the API server gives requests a higher priority.
#
# Not for a cluster with EKS Auto Mode, which runs a Karpenter of its own.
#
# Startup: the controller exits when it cannot reach EC2 or read the
# cluster from the EKS API (pkg/operator/operator.go), so a wrong role,
# region, or cluster name shows as a pod that keeps restarting.
#
# Interruptions: with `interruptionQueue`, the controller drains a node
# when AWS announces a Spot interruption, a scheduled maintenance event, or
# a stop. Without a queue it learns of a lost instance only afterwards. The
# queue and the EventBridge rules that fill it are created outside Kix. The
# controller starts without an error when the queue does not exist, so the
# alert KarpenterInterruptionQueueUnread reports it.
#
# Deleting: an EC2NodeClass, a NodeClaim, and a Node each carry the
# finalizer karpenter.sh/termination, which only the running controller
# removes, after it has terminated the instance or deleted the instance
# profile. Every kind names the Deployment as its `controller`, so
# `kix deploy --prune` deletes node pools first, waits until their
# instances are gone, and then deletes the controller. Removing the
# controller by hand first leaves nodes that cannot be deleted and
# instances that keep running.
#
# Replicas: one leads and the others wait. One replica at availability none
# and pod, two from node up. While no replica runs, existing nodes keep
# working, and no node is added or removed.
#
# Feature gates: `env.FEATURE_GATES` and `env.AWS_FEATURE_GATES` turn on
# upstream's alpha features. NodeOverlay and CapacityBuffer objects are read
# only with their gates on. PodDeletionCostManagement needs `patch` on pods,
# which this package does not grant.
#
# Alerts, with `metrics.enabled` and a prometheus dependency:
#   KarpenterDown (critical)              no replica answers a scrape.
#   KarpenterNodeClassNotReady (warning)  an EC2NodeClass is not ready, so
#                                         its pools start no nodes.
#   KarpenterNodePoolNotReady (warning)   the same for a NodePool.
#   KarpenterNodePoolNearLimit (warning)  a pool uses over 90% of a limit.
#   KarpenterCloudErrors (warning)        AWS calls keep failing.
#   KarpenterInterruptionQueueUnread (warning)
#                                         the interruption queue is missing or
#                                         the role may not read it.
#   KarpenterStateNotSynced (critical)    the controller's view of the nodes
#                                         is stale, which stops scaling.
#   KarpenterReconcileErrors (warning)    reconciles of one kind fail.
#
# `out`:
#   out.crds.NodePool, out.crds.EC2NodeClass   handles for scope.mkCR.
#   out.clusterName, out.region                as configured.
#   out.interruptionQueue                      the queue's name, or null.
#   out.nodeRoles                              as configured.
#   out.tags                                   tags for every node pool.
#   out.iamPolicies                            policy name to IAM policy.
#   out.version                                the version `image.tag` names.
#
# Upgrades: move `release` here, the tags in crds/sources.txt and
# iam/update.py, and rbac.nix with the chart's templates. Compare
# `out.iamPolicies` before and after, and update the role in AWS before the
# deploy. A new release can change how nodes are launched, which makes
# Karpenter replace existing nodes within each pool's disruption budgets.
# 1.16.0 keeps the nodes that 1.15 started, and 1.15 keeps the nodes that
# 1.16 started. To go back, remove what only 1.16 accepts (`amiDriftAction`,
# gp3a and io2a volumes, an expression in `volumeSize`), then deploy the
# previous Kix version. Upstream keeps the 1.16 definitions when it goes back.
# Kix puts back the 1.15 ones, and the API server then drops the 1.16 fields
# from every NodePool and EC2NodeClass that is written.
#
# root = the Deployment.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  release = "1.16.0";

  name = scope.instanceName;
  ns = scope.namespaceName;

  vendored = file: (builtins.fromJSON (builtins.readFile ./crds/${file})).spec;
  rules = import ./rbac.nix { inherit (scope) rbac; };
  iamPolicies = import ./iam.nix { inherit lib; };
  tags = import ./tags.nix { inherit lib; };

  # Defaults of --metrics-port, --health-probe-port, and
  # --leader-election-name (karpenter pkg/operator/options/options.go).
  metricsPort = 8080;
  healthPort = 8081;
  leaseName = "karpenter-leader-election";

  # The user of the image and of upstream's chart.
  uid = 65532;

  controllerCredentials =
    controllerIdentity:
    let
      credentials = kix.cloudIdentity.use {
        inherit scope;
        dep = controllerIdentity;
        cloud = "aws";
        supportedClouds = [ "aws" ];
        arg = "controllerIdentity";
      };
    in
    if credentials.secret != null then
      scope.fail {
        dependency = "controllerIdentity";
        message = "`deps.controllerIdentity` is a Secret instance, but this package gives Karpenter an IAM role and reads no access keys.";
        fix = "Set `deps.controllerIdentity = kix.cloudIdentity.aws { roleArn = \"arn:aws:iam::<account>:role/<role>\"; };`.";
      }
    else
      credentials;

  # Conditions carry the generation they were written for (operatorpkg's
  # status conditions), so an old Ready does not count for a new spec.
  ready = {
    condition = {
      type = "Ready";
      status = "True";
    };
  };

  # The reasons after which the controller stops retrying until the spec
  # changes (reconcile.TerminalError and the kubelet check in
  # pkg/controllers/nodeclass/validation.go). A missing subnet, image, or
  # permission is retried, so it is not listed. NodeClassCELDisabled is
  # not listed either: turning on the NodeClassCEL feature gate clears it
  # without a new spec, so an old report must not fail that deploy.
  finalValidationReasons = [
    "InvalidKubeletConfiguration"
    "KubeletExpressionInvalid"
    "KubeletExpressionEvaluationFailed"
    "BlockDeviceMappingExpressionInvalid"
    "BlockDeviceMappingExpressionEvaluationFailed"
    "UnsupportedKubeletConfiguration"
    "TagValidationFailed"
  ];
in
{
  meta = {
    version = release;
    description = "Karpenter for Amazon EKS, which adds EC2 nodes for pods that do not fit and removes nodes that are not needed";
    owner = "platform";
    scope = "cluster";
    defaultAliases = [ "karpenter" ];
    conflictsWith = [
      {
        key = "cluster:karpenter";
        reason = "Two Karpenter controllers would act on the same NodePools and start instances twice.";
      }
    ];
    # Labels and annotations that Karpenter reads on pods and nodes
    # (pkg/apis/v1/labels.go in both repositories).
    annotationDomains = [
      "karpenter.sh"
      "karpenter.k8s.aws"
    ];
    k8s.supported = {
      minVersion = "1.32";
      maxVersion = "1.37";
      source = "the compatibility matrix at karpenter.sh/v1.16/upgrading/compatibility";
    };
    # The EC2, EKS, IAM, SSM, SQS, and Pricing APIs.
    network.intents.awsApi.egress = [
      {
        to = "world";
        ports = [
          {
            port = 443;
            protocol = "TCP";
          }
        ];
      }
    ];
  };

  options = {
    image = kix.options.image {
      repository = "public.ecr.aws/karpenter/controller";
      tag = release;
      digest = "sha256:d1f8b8dcfaa32613bebf380f3d8138dc26d7c515ddf98054518e655bf89fce06";
    };

    clusterName = lib.mkOption {
      type = lib.types.strMatching "[0-9A-Za-z][A-Za-z0-9_-]{0,99}";
      example = "my-cluster";
      description = "Name of the EKS cluster in AWS (`CLUSTER_NAME`). Karpenter reads the cluster's endpoint by this name and tags every instance with it. Changing it on a running cluster makes Karpenter lose track of the instances it started.";
    };

    region = lib.mkOption {
      type = lib.types.strMatching "[a-z]+(-[a-z]+)+-[0-9]+";
      example = "eu-central-1";
      description = "AWS region of the cluster (`AWS_REGION`).";
    };

    clusterEndpoint = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "https://.+");
      default = null;
      description = "API server URL that new nodes connect to (`CLUSTER_ENDPOINT`). When null, Karpenter reads it from the EKS API.";
    };

    nodeRoles = lib.mkOption {
      type = lib.types.nonEmptyListOf (lib.types.strMatching "[A-Za-z0-9+=,.@_/-]+");
      example = [ "karpenter-node" ];
      description = "Names of the IAM roles that nodes may run as, without the `arn:...:role/` prefix. `out.iamPolicies` lets the controller pass only these roles to EC2, and a `karpenter-node-pool` instance may name only these roles.";
    };

    interruptionQueue = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9_-]{1,80}");
      default = null;
      example = "my-cluster-karpenter";
      description = "Name of the SQS queue that receives EC2 interruption events (`INTERRUPTION_QUEUE`). Karpenter then drains a node before AWS takes the instance away. When null, Karpenter does not read interruption events.";
    };

    zonalShift = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Stop starting nodes in an availability zone that Amazon Application Recovery Controller has shifted away (`ENABLE_ZONAL_SHIFT`). Turn on zonal shift for the EKS cluster first, otherwise the controller exits at start.";
    };

    tags = lib.mkOption {
      inherit (tags) type;
      default = { };
      example = {
        team = "platform";
      };
      description = "AWS tags for the instances, volumes, network interfaces, launch templates, and instance profiles of every `karpenter-node-pool` instance. A node pool can add its own.";
    };

    env = kix.options.env // {
      description = "Extra environment variables for the controller, such as `BATCH_MAX_DURATION` or `FEATURE_GATES`. Every Karpenter flag has one. Variables that the package sets from its options are refused.";
    };

    # The values upstream's installation guide uses. The controller keeps
    # every pod and node in memory, so memory grows with the cluster.
    resources = kix.options.resources {
      requests = {
        cpu = "1";
        memory = "1Gi";
      };
      limits = {
        cpu = "1";
        memory = "1Gi";
      };
    };

    metrics = kix.options.monitor;
  };

  assertions =
    {
      config,
      deps,
      clusterConfig,
      ...
    }:
    [
      (kix.image.checkRelease {
        inherit (config) image;
        inherit release;
        reason = "this package's CustomResourceDefinitions, roles, and IAM policies are from Karpenter ${release}";
        fix = "To update the package itself in Kix, set release in kix/packages/experimental/karpenter/default.nix, update the version in crds/sources.txt and iam/update.py, compare rbac.nix with charts/karpenter/templates, and run uv run scripts/vendor-crds.py karpenter.";
      })
      {
        assertion = (deps.controllerIdentity or null) != null;
        dependency = "controllerIdentity";
        message = "`deps.controllerIdentity` is not set. Karpenter needs an IAM role to start and terminate EC2 instances.";
        fix = "Set `deps.controllerIdentity = kix.cloudIdentity.aws { roleArn = \"arn:aws:iam::<account>:role/<role>\"; };`.";
      }
      {
        assertion = clusterConfig.cluster.capabilities.nodeAutoscaling == true;
        message = "Karpenter adds and removes nodes, but `cluster.capabilities.nodeAutoscaling` is not true, so other packages would treat the nodes in `cluster.nodes` as the complete list.";
        fix = "Add `cluster.capabilities.nodeAutoscaling = true;` to the cluster definition.";
      }
      (tags.assertion "tags" config.tags)
    ];

  build = [
    (
      {
        self,
        config,
        controllerIdentity ? null,
        prometheus ? null,
        ...
      }:
      let
        inherit (scope.rbac) mkClusterRoleSet mkRoleSet;
        credentials = controllerCredentials controllerIdentity;

        subjects = [
          {
            kind = "ServiceAccount";
            name = self.serviceAccount.out.name;
            namespace = ns;
          }
        ];

        fromOption = option: {
          from = "the ${option} option";
          fix = "Remove it from env and set ${option} instead.";
        };
        resourceRef = resource: divisor: {
          valueFrom.resourceFieldRef = {
            containerName = "controller";
            inherit resource divisor;
          };
        };

        env = kix.mkEnvVars (
          kix.mergeEnv {
            inherit scope;
            owned = [
              ({ vars.CLUSTER_NAME = config.clusterName; } // fromOption "clusterName")
              ({ vars.AWS_REGION = config.region; } // fromOption "region")
              ({ vars.CLUSTER_ENDPOINT = config.clusterEndpoint; } // fromOption "clusterEndpoint")
              ({ vars.INTERRUPTION_QUEUE = config.interruptionQueue; } // fromOption "interruptionQueue")
              (
                { vars.ENABLE_ZONAL_SHIFT = if config.zonalShift then "true" else null; } // fromOption "zonalShift"
              )
              {
                vars = {
                  METRICS_PORT = toString metricsPort;
                  HEALTH_PROBE_PORT = toString healthPort;
                };
                from = "the package, whose probes, metrics Service, and network policy use these ports";
                fix = "Remove it from env.";
              }
              {
                vars.SYSTEM_NAMESPACE.valueFrom.fieldRef.fieldPath = "metadata.namespace";
                names = [
                  "DISABLE_LEADER_ELECTION"
                  "LEADER_ELECTION_NAME"
                  "LEADER_ELECTION_NAMESPACE"
                ];
                from = "the package, which grants access to one leader election lease in its own namespace";
                fix = "Remove it from env.";
              }
              {
                vars = {
                  CPU_REQUESTS = resourceRef "requests.cpu" "1m";
                  MEMORY_LIMIT = resourceRef "limits.memory" "0";
                };
                from = "the resources option";
                fix = "Remove it from env and set resources instead.";
              }
            ];
          } config.env
        );
      in
      {
        serviceAccount =
          {
            apiVersion = "v1";
            kind = "ServiceAccount";
            inherit name;
          }
          |> credentials.bind
          |> scope.mkResource;

        clusterRoles = mkClusterRoleSet scope {
          inherit subjects;
          roles = {
            "${name}-core" = rules.core;
            ${name} = rules.aws;
          };
        };
        leaderElectionRole = mkRoleSet scope {
          inherit subjects;
          roles.${name} = rules.leaderElection leaseName;
        };
        # Karpenter gives new nodes the address of the Service kube-dns.
        dnsRole = mkRoleSet (scope.forNamespace "kube-system") {
          inherit subjects;
          roles."${name}-dns" = rules.dns;
        };

        # Lets the built-in `admin` role manage node pools.
        adminRole = scope.mkClusterResource {
          apiVersion = "rbac.authorization.k8s.io/v1";
          kind = "ClusterRole";
          name = "${name}-admin";
          labels."rbac.authorization.k8s.io/aggregate-to-admin" = "true";
          extra.rules = rules.admin;
        };

        crds = {
          # Deleting a pool or a claim terminates its instances, with
          # everything on their local disks.
          nodePools = scope.mkCRD {
            spec = vendored "nodepools.karpenter.sh.json";
            holdsData = true;
            controller = self.deployment;
            # The controller checks a spec once and does not retry
            # (pkg/controllers/nodepool/validation/controller.go).
            readiness = ready // {
              failed = [
                {
                  condition = {
                    type = "ValidationSucceeded";
                    status = "False";
                    reason = "NodePoolValidationFailed";
                  };
                }
              ];
            };
            usesAtLeast = _: { };
          };
          nodeClaims = scope.mkCRD {
            spec = vendored "nodeclaims.karpenter.sh.json";
            holdsData = true;
            controller = self.deployment;
            readiness = ready;
            usesAtLeast = _: { };
          };
          # The finalizer keeps a class until no NodeClaim uses it, so
          # deleting one by itself ends no instance.
          ec2NodeClasses = scope.mkCRD {
            spec = vendored "ec2nodeclasses.karpenter.k8s.aws.json";
            holdsData = false;
            controller = self.deployment;
            readiness = ready // {
              failed =
                map (reason: {
                  condition = {
                    type = "ValidationSucceeded";
                    status = "False";
                    inherit reason;
                  };
                }) finalValidationReasons
                ++ [
                  # An alias that this Kubernetes version does not support
                  # (pkg/controllers/nodeclass/ami.go).
                  {
                    condition = {
                      type = "AMIsReady";
                      status = "False";
                      reason = "UnsupportedAlias";
                    };
                  }
                ];
            };
            usesAtLeast = _: { };
          };
          nodeOverlays = scope.mkCRD {
            spec = vendored "nodeoverlays.karpenter.sh.json";
            holdsData = false;
            controller = self.deployment;
            usesAtLeast = _: { };
          };
          capacityBuffers = scope.mkCRD {
            spec = vendored "capacitybuffers.autoscaling.x-k8s.io.json";
            holdsData = false;
            controller = self.deployment;
            usesAtLeast = _: { };
          };
        };

        deployment = scope.mkDeployment {
          inherit name;
          requires =
            builtins.attrValues self.crds
            ++ builtins.attrValues self.clusterRoles
            ++ builtins.attrValues self.leaderElectionRole
            ++ builtins.attrValues self.dnsRole;
          spec = {
            replicas = kix.availability.pick availability {
              none = 1;
              pod = 1;
              node = 2;
              zone = 2;
            };
            selector.matchLabels = scope.selectorLabels;
            template = {
              metadata.labels = scope.selectorLabels;
              spec = {
                serviceAccount = self.serviceAccount;
                priorityClassName = "system-cluster-critical";
                terminationGracePeriodSeconds = 30;
                # Karpenter reads its configuration from variables, and
                # service links would add KARPENTER_* ones.
                enableServiceLinks = false;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = uid;
                  runAsGroup = uid;
                  fsGroup = uid;
                  seccompProfile.type = "RuntimeDefault";
                };
                nodeSelector."kubernetes.io/os" = "linux";
                affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
                  {
                    matchExpressions = [
                      {
                        key = "karpenter.sh/nodepool";
                        operator = "DoesNotExist";
                      }
                    ];
                  }
                ];
                tolerations = [
                  {
                    key = "CriticalAddonsOnly";
                    operator = "Exists";
                  }
                ];
                containers = [
                  {
                    name = "controller";
                    image = kix.image.ref config.image;
                    inherit env;
                    ports = [
                      (kix.port "http-metrics" metricsPort)
                      (kix.port "http" healthPort)
                    ];
                    # The chart's timings. The first start waits for EC2's
                    # instance types.
                    livenessProbe = {
                      httpGet = {
                        path = "/healthz";
                        port = "http";
                      };
                      initialDelaySeconds = 30;
                      timeoutSeconds = 30;
                    };
                    readinessProbe = {
                      httpGet = {
                        path = "/readyz";
                        port = "http";
                      };
                      initialDelaySeconds = 5;
                      timeoutSeconds = 30;
                    };
                    resources = config.resources;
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
          # With one replica, let the old pod stop first, as the chart does. A
          # second pod may find no room, because Karpenter adds no node for
          # itself. With two, Kix sets the strategy.
          // lib.optionalAttrs (!(kix.availability.atLeast "node" availability)) {
            strategy.rollingUpdate.maxUnavailable = 1;
          };
        };

        metricsService =
          if config.metrics.enabled && prometheus != null then
            self.deployment
            |> kix.service.fromWorkload {
              name = "${name}-metrics";
              ports = [
                {
                  name = "metrics";
                  port = metricsPort;
                  targetPort = "http-metrics";
                  protocol = "TCP";
                }
              ];
            }
            |> scope.mkResource
          else
            null;

        root = {
          resource = self.deployment;
          requires = [ self.adminRole ] ++ lib.optional (self.metricsService != null) self.metricsService;
          out = {
            crds = {
              NodePool = self.crds.nodePools;
              EC2NodeClass = self.crds.ec2NodeClasses;
            };
            inherit (config)
              clusterName
              region
              interruptionQueue
              nodeRoles
              tags
              ;
            iamPolicies = iamPolicies {
              inherit (config)
                clusterName
                region
                nodeRoles
                interruptionQueue
                zonalShift
                ;
              inherit (credentials.identity.value) roleArn;
            };
            version = kix.image.version config.image;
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
        sel = ''namespace="${ns}",service="${name}-metrics"'';
        controller = "Karpenter controller ${ns}/${name}";
        logs = "Check the logs of Deployment ${ns}/${name}.";
        # One series per object, whichever replica reports it.
        notReady =
          kind:
          ''max by (namespace, service, name) (operator_${kind}_status_condition_count{${sel},type="Ready",status!="True"}) > 0'';
      in
      kix.monitor {
        service = "metricsService";
        alerts = {
          KarpenterDown = {
            expr = kix.targetDownExpr { selector = sel; };
            "for" = "10m";
            severity = "critical";
            summary = "Karpenter is down.";
            description = "Prometheus could not scrape any replica of the ${controller} for 10 minutes. Running nodes keep working, but no node is added for pending pods and no node is removed. Check the pods of Deployment ${ns}/${name}: the controller exits at start when it cannot reach the EC2 and EKS APIs with its IAM role.";
          };
          KarpenterNodeClassNotReady = {
            expr = notReady "ec2nodeclass";
            "for" = "15m";
            severity = "warning";
            summary = "A Karpenter EC2NodeClass is not ready.";
            description = "EC2NodeClass {{ $labels.name }} has not been ready for 15 minutes, so Karpenter starts no new nodes from it. Run `kubectl describe ec2nodeclass {{ $labels.name }}` to see which subnet, security group, image, or permission is missing.";
          };
          KarpenterNodePoolNotReady = {
            expr = notReady "nodepool";
            "for" = "15m";
            severity = "warning";
            summary = "A Karpenter NodePool is not ready.";
            description = "NodePool {{ $labels.name }} has not been ready for 15 minutes, so Karpenter starts no new nodes in it. Run `kubectl describe nodepool {{ $labels.name }}` to see the reason.";
          };
          KarpenterNodePoolNearLimit = {
            expr = "max by (namespace, service, nodepool, resource_type) (karpenter_nodepools_usage{${sel}}) / max by (namespace, service, nodepool, resource_type) (karpenter_nodepools_limit{${sel}} > 0) > 0.9";
            "for" = "15m";
            severity = "warning";
            summary = "A Karpenter NodePool is close to its limit.";
            description = "NodePool {{ $labels.nodepool }} uses {{ $value | humanizePercentage }} of its {{ $labels.resource_type }} limit. At the limit, Karpenter adds no more nodes to it and new pods stay pending. Raise `nodePool.limits` if the cluster needs more nodes.";
          };
          # The other error values are part of normal work: an instance that
          # is already gone, a class that is not ready yet (which has its
          # own alert), and an instance type that AWS has run out of, for
          # which Karpenter tries another.
          KarpenterCloudErrors = {
            expr = ''sum by (namespace, service, method) (rate(karpenter_cloudprovider_errors_total{${sel},error="unknown"}[10m])) > 0'';
            "for" = "20m";
            severity = "warning";
            summary = "Karpenter's calls to AWS keep failing.";
            description = "{{ $labels.method }} calls of the ${controller} have failed for 20 minutes. Nodes may not be added or removed, and instances may keep running. ${logs} A denied call names the missing IAM permission.";
          };
          KarpenterStateNotSynced = {
            expr = "max by (namespace, service) (karpenter_cluster_state_synced{${sel}}) == 0";
            "for" = "15m";
            severity = "critical";
            summary = "Karpenter's view of the cluster is out of date.";
            description = "The ${controller} has not matched its list of nodes with the cluster for 15 minutes. Until it does, it adds and removes no nodes. ${logs}";
          };
          KarpenterReconcileErrors = kix.reconcileErrorsAlert {
            selector = sel;
            operator = "Karpenter instance ${ns}/${name}";
            summary = "Karpenter is failing to reconcile resources.";
            impact = "nodes or node pools it manages may be out of date";
            nextStep = logs;
          };
        }
        // lib.optionalAttrs (config.interruptionQueue != null) {
          # The controller asks the queue again every 20 seconds, also when it
          # is empty. When a call fails, the pauses between its attempts grow
          # to 17 minutes, so a count of errors would drop again.
          KarpenterInterruptionQueueUnread = {
            expr = ''sum by (namespace, service) (increase(controller_runtime_reconcile_total{${sel},controller="interruption",result!="error"}[15m])) == 0'';
            "for" = "5m";
            severity = "warning";
            summary = "Karpenter cannot read its interruption queue.";
            description = "The ${controller} has not read its interruption queue for 15 minutes, so it does not drain nodes before AWS stops them. Check that the SQS queue in `interruptionQueue` exists in the cluster's region and that the controller's IAM role has the `interruption` policy from `out.iamPolicies`. ${logs}";
          };
        };
      } args
    )
  ];
}
