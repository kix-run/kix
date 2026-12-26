# Tests for kix/packages/experimental/karpenter and karpenter-node-pool: the
# refusals and warnings, the IAM policies filled in for a cluster, what a node
# pool takes from the controller instance, the order in which a prune deletes
# pools and the controller, the version of the vendored sources, and the alert
# rules.

{
  lib,
  eval,
  kixlib,
  kixKeys,
  mkCluster,
  manifests,
  ofKind,
  byName,
  evalFails,
  alertRulesOf,
  allSelect,
  prometheusStub,
  ...
}:

let
  karpenter = import ../../../packages/experimental/karpenter;
  nodePool = import ../../../packages/experimental/karpenter-node-pool;
  tagHelpers = import ../../../packages/experimental/karpenter/tags.nix { inherit lib; };

  baseConfig = {
    clusterName = "test";
    region = "eu-central-1";
    nodeRoles = [ "test-node" ];
  };
  poolConfig = {
    nodeClass.amiSelectorTerms = [ { alias = "al2023@v20261209"; } ];
    nodePool.limits.cpu = "10";
  };

  clusterWith =
    {
      config ? { },
      roleArn ? "arn:aws:iam::111122223333:role/controller",
      pool ? { },
      extra ? { },
    }:
    mkCluster [
      (import ../../flavors/eks.nix)
      { cluster.capabilities.nodeAutoscaling = lib.mkOverride 900 true; }
      extra
      {
        instances.kube-system = {
          karpenter = {
            package = karpenter;
            deps.controllerIdentity = kixlib.cloudIdentity.aws { inherit roleArn; };
            config = baseConfig // config;
          };
          general = {
            package = nodePool;
            config = lib.recursiveUpdate poolConfig pool;
          };
        };
      }
    ];
  instanceOf = cluster: name: cluster.instances.kube-system.${name};
  policiesOf = args: (instanceOf (clusterWith args) "karpenter").out.iamPolicies;

  # Rules of the warnings that the pool raises.
  poolWarnings =
    args: map (w: w.rule) (instanceOf (clusterWith args) "general")._diagnostics.warnings;
  hasWarning = rule: args: builtins.any (lib.hasSuffix rule) (poolWarnings args);

  poolManifest = args: byName "general" (ofKind "NodePool" (manifests (clusterWith args)));
  classManifest = args: byName "general" (ofKind "EC2NodeClass" (manifests (clusterWith args)));

  osIs = os: [
    {
      key = "kubernetes.io/os";
      operator = "In";
      values = [ os ];
    }
  ];
  gpuOnly.nodePool.template.spec.requirements = [
    {
      key = "karpenter.k8s.aws/instance-gpu-count";
      operator = "Gt";
      values = [ "0" ];
    }
  ];

  hashOf = resource: builtins.unsafeDiscardStringContext resource.out.identityHash;
  dependsOn = m: m.metadata.annotations.${kixKeys.dependsOn} or "";
in
{
  # Each refusal, beside a cluster that builds.
  karpenter-refusals =
    let
      ok = !(evalFails (clusterWith { }));
      refused = {
        noAutoscaling = clusterWith {
          extra.cluster.capabilities.nodeAutoscaling = lib.mkForce false;
        };
        reservedTag = clusterWith { config.tags."karpenter.sh/nodepool" = "x"; };
        reservedPoolTag = clusterWith { pool.nodeClass.tags."kubernetes.io/cluster/test" = "owned"; };
        otherRelease = clusterWith { config.image.tag = "1.14.0"; };
        ownedVariable = clusterWith { config.env.CLUSTER_NAME = "other"; };
        noLimits = clusterWith { pool.nodePool.limits = lib.mkForce { }; };
        unknownRole = clusterWith { pool.nodeClass.role = "other-node"; };
        roleAndProfile = clusterWith {
          pool.nodeClass = {
            role = "test-node";
            instanceProfile = "profile";
          };
        };
        windowsImageOnLinux = clusterWith {
          pool = {
            nodeClass.amiSelectorTerms = [ { alias = "windows2022@latest"; } ];
            nodePool.template.spec.requirements = osIs "linux";
          };
        };
        linuxImageOnWindows = clusterWith {
          pool.nodePool.template.spec.requirements = osIs "windows";
        };
        ownClassRef = clusterWith { pool.nodePool.template.spec.nodeClassRef.name = "x"; };
        ambiguousRole = clusterWith {
          config.nodeRoles = [
            "a"
            "b"
          ];
        };
      };
      built = builtins.attrNames (lib.filterAttrs (_: c: !(evalFails c)) refused);
    in
    (ok && built == [ ])
    || throw "karpenter refusals: the valid cluster builds: ${builtins.toJSON ok}, not refused: ${builtins.toJSON built}";

  # Every placeholder of upstream's template is filled in, with the partition
  # and account of the role ARN, and only the listed roles can be passed to
  # an instance.
  karpenter-iam-policies =
    let
      policies = policiesOf {
        roleArn = "arn:aws-cn:iam::444455556666:role/controller";
        config = {
          nodeRoles = [
            "a"
            "b"
          ];
          interruptionQueue = "queue";
        };
        pool.nodeClass.role = "a";
      };
      text = builtins.toJSON policies;
      passRole = lib.findFirst (
        s: builtins.elem "iam:PassRole" (lib.toList s.Action)
      ) null policies.iam-integration.Statement;
      plain = builtins.attrNames (policiesOf { });
      # AWS counts a managed policy without its whitespace.
      tooLong = builtins.attrNames (
        lib.filterAttrs (_: p: builtins.stringLength (builtins.toJSON p) > 6144) policies
      );
    in
    (
      !(lib.hasInfix "\${" text)
      && !(lib.hasInfix "arn:aws:" text)
      && lib.hasInfix "arn:aws-cn:sqs:eu-central-1:444455556666:queue" text
      &&
        passRole.Resource == [
          "arn:aws-cn:iam::444455556666:role/a"
          "arn:aws-cn:iam::444455556666:role/b"
        ]
      && policies ? interruption
      &&
        plain == [
          "eks-integration"
          "iam-integration"
          "node-lifecycle"
          "resource-discovery"
        ]
      && tooLong == [ ]
    )
    || throw "karpenter IAM policies: ${text}, without a queue: ${builtins.toJSON plain}, too long: ${builtins.toJSON tooLong}";

  # The pool takes the discovery tag, the role, and the tags from the
  # controller instance, and its own tags win.
  karpenter-node-pool-defaults =
    let
      class =
        (classManifest {
          config.tags = {
            team = "platform";
            env = "test";
          };
          pool.nodeClass.tags.env = "pool";
        }).spec;
      discovery = [ { tags."karpenter.sh/discovery" = "test"; } ];
      pool = (poolManifest { }).spec;
    in
    (
      class.role == "test-node"
      && class.subnetSelectorTerms == discovery
      && class.securityGroupSelectorTerms == discovery
      &&
        class.tags == {
          team = "platform";
          env = "pool";
        }
      && pool.template.spec.nodeClassRef.name == "general"
      && pool.disruption.consolidateAfter == "1m"
      && pool.limits.cpu == "10"
    )
    || throw "karpenter-node-pool defaults: ${builtins.toJSON { inherit class pool; }}";

  # A prune deletes in the reverse order of these dependencies: the pool, its
  # node class, and the controller last. A pod placed with out.nodeSelector
  # waits for the pool.
  karpenter-deletion-order =
    let
      cluster = clusterWith { };
      controller = hashOf (instanceOf cluster "karpenter").raw.deployment;
      pool = (instanceOf cluster "general").raw;
      ms = manifests cluster;
      poolDeps = dependsOn (byName "general" (ofKind "NodePool" ms));
      classDeps = dependsOn (byName "general" (ofKind "EC2NodeClass" ms));
      selector = (instanceOf cluster "general").out.nodeSelector."karpenter.sh/nodepool";
    in
    (
      lib.hasInfix "controller:${controller}" poolDeps
      && lib.hasInfix "controller:${controller}" classDeps
      && lib.hasInfix (hashOf pool.nodeClass) poolDeps
      && builtins.hasContext selector
      && builtins.unsafeDiscardStringContext selector == "general"
    )
    || throw "karpenter deletion order: NodePool depends on ${poolDeps}, EC2NodeClass on ${classDeps}";

  # A setting that Karpenter rejects for good fails a deploy at once. A state
  # that it retries does not, such as an image it has not found yet.
  karpenter-final-rejections =
    let
      readiness = builtins.fromJSON (classManifest { }).metadata.annotations.${kixKeys.readiness};
      reasonsOf =
        type: map (f: f.condition.reason) (builtins.filter (f: f.condition.type == type) readiness.failed);
    in
    (
      builtins.elem "UnsupportedKubeletConfiguration" (reasonsOf "ValidationSucceeded")
      && reasonsOf "AMIsReady" == [ "UnsupportedAlias" ]
      && reasonsOf "SubnetsReady" == [ ]
    )
    || throw "karpenter final rejections: ${builtins.toJSON readiness}";

  # Two controllers at node level, never on a node that Karpenter manages.
  karpenter-placement =
    let
      deployment = byName "karpenter" (
        ofKind "Deployment" (
          manifests (clusterWith {
            extra.instances.kube-system.karpenter.availability = "node";
          })
        )
      );
      terms =
        deployment.spec.template.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms;
    in
    (
      deployment.spec.replicas == 2
      && lib.all (
        t:
        builtins.elem {
          key = "karpenter.sh/nodepool";
          operator = "DoesNotExist";
        } t.matchExpressions
      ) terms
    )
    || throw "karpenter placement: ${builtins.toJSON deployment.spec}";

  # Requirements of the user's own do not open the pool to Spot instances or
  # to another architecture. A key that they name is left alone.
  karpenter-node-pool-base-requirements =
    let
      valuesOf =
        requirements: lib.mapAttrs (_: map (r: r.values)) (builtins.groupBy (r: r.key) requirements);
      requirementsOf = pool: valuesOf (poolManifest { inherit pool; }).spec.template.spec.requirements;
      gpu = requirementsOf gpuOnly;
      windows = requirementsOf {
        nodeClass = {
          amiSelectorTerms = [ { id = "ami-0123"; } ];
          amiFamily = "Windows2022";
        };
      };
      arm = requirementsOf {
        nodePool.template.spec.requirements = [
          {
            key = "kubernetes.io/arch";
            operator = "In";
            values = [ "arm64" ];
          }
        ];
      };
    in
    (
      gpu == {
        "karpenter.k8s.aws/instance-gpu-count" = [ [ "0" ] ];
        "kubernetes.io/os" = [ [ "linux" ] ];
        "kubernetes.io/arch" = [ [ "amd64" ] ];
        "karpenter.sh/capacity-type" = [ [ "on-demand" ] ];
      }
      && windows."kubernetes.io/os" == [ [ "windows" ] ]
      && arm."kubernetes.io/arch" == [ [ "arm64" ] ]
      && arm."karpenter.sh/capacity-type" == [ [ "on-demand" ] ]
    )
    || throw "karpenter-node-pool base requirements: ${builtins.toJSON { inherit gpu windows arm; }}";

  karpenter-node-pool-warnings =
    let
      capacity = operator: values: {
        nodePool.template.spec.requirements = [
          {
            key = "karpenter.sh/capacity-type";
            inherit operator values;
          }
        ];
      };
      got = {
        default = hasWarning "latestImage" { } || hasWarning "spotWithoutQueue" { };
        latest = hasWarning "latestImage" {
          pool.nodeClass.amiSelectorTerms = [ { alias = "al2023@latest"; } ];
        };
        spot = hasWarning "spotWithoutQueue" { pool = capacity "In" [ "spot" ]; };
        spotNotExcluded = hasWarning "spotWithoutQueue" { pool = capacity "NotIn" [ "on-demand" ]; };
        spotExcluded = hasWarning "spotWithoutQueue" { pool = capacity "NotIn" [ "spot" ]; };
        anyCapacity = hasWarning "spotWithoutQueue" { pool = capacity "Exists" [ ]; };
        noCapacityKey = hasWarning "spotWithoutQueue" { pool = gpuOnly; };
        spotWithQueue = hasWarning "spotWithoutQueue" {
          config.interruptionQueue = "queue";
          pool = capacity "In" [ "spot" ];
        };
      };
    in
    got == {
      default = false;
      latest = true;
      spot = true;
      spotNotExcluded = true;
      spotExcluded = false;
      anyCapacity = true;
      noCapacityKey = false;
      spotWithQueue = false;
    }
    || throw "karpenter-node-pool warnings: ${builtins.toJSON got}";

  # With one replica the old pod may stop first. With two, Kix's own strategy
  # stays.
  karpenter-update-strategy =
    let
      strategyAt =
        level:
        (byName "karpenter" (
          ofKind "Deployment" (
            manifests (clusterWith {
              extra = {
                cluster.availability.default = level;
                cluster.capabilities.availabilityZones = [
                  "a"
                  "b"
                ];
              };
            })
          )
        )).spec.strategy.rollingUpdate;
      got = lib.genAttrs [ "none" "pod" "node" ] strategyAt;
    in
    got == {
      none.maxUnavailable = 1;
      pod.maxUnavailable = 1;
      node = {
        maxSurge = 0;
        maxUnavailable = 1;
      };
    }
    || throw "karpenter update strategy: ${builtins.toJSON got}";

  karpenter-reserved-tags =
    let
      check = tagHelpers.assertion "tags";
    in
    (
      (check { team = "x"; }).assertion
      && !(check { "eks:eks-cluster-name" = "x"; }).assertion
      && lib.hasInfix "kubernetes.io/cluster/a" (check { "kubernetes.io/cluster/a" = "owned"; }).message
    )
    || throw "karpenter reserved tags";

  # crds/sources.txt and iam/update.py name the package's release.
  karpenter-sources-match-release =
    let
      dir = ../../../packages/experimental/karpenter;
      inherit
        (eval.callPackagePhase1 {
          package = karpenter;
          scope = {
            instanceName = "karpenter";
            namespaceName = "kube-system";
          };
        })
        meta
        ;
      urls = builtins.filter (lib.hasPrefix "https://") (
        lib.splitString "\n" (builtins.readFile (dir + "/crds/sources.txt"))
      );
      stray = builtins.filter (u: !(lib.hasInfix "/v${meta.version}/" u)) urls;
      policies = lib.hasInfix meta.version (builtins.readFile (dir + "/iam/update.py"));
    in
    (urls != [ ] && stray == [ ] && policies)
    || throw "karpenter ${meta.version}: CRD URLs at another release: ${builtins.toJSON stray}, iam/update.py names it: ${builtins.toJSON policies}";

  # The alerts select the metrics Service, and none render with metrics off.
  karpenter-alerts =
    let
      rulesWith =
        enabled: queue:
        alertRulesOf "PrometheusRule" "karpenter" (
          manifests (clusterWith {
            config = {
              metrics.enabled = enabled;
              interruptionQueue = queue;
            };
            extra.instances.monitoring.prometheus.package = prometheusStub;
          })
        );
      rules = rulesWith true "queue";
    in
    (
      allSelect ''namespace="kube-system",service="karpenter-metrics"'' rules
      && builtins.length (builtins.attrNames rules) == 8
      && !(rulesWith true null ? KarpenterInterruptionQueueUnread)
      && rulesWith false null == null
    )
    || throw "karpenter alerts: ${builtins.toJSON rules}";
}
