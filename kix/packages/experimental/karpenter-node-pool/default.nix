# karpenter-node-pool: one kind of node that Karpenter may start: a NodePool
# (which pods it serves, which instance types, how many) and the
# EC2NodeClass it uses (machine image, subnets, security groups, IAM role).
# Both are cluster-scoped and take the instance name.
#
# Dependencies:
#   karpenter   a karpenter instance.
#
# Minimal instance:
#
#   instances.kube-system.general = {
#     package = packages.experimental.karpenter-node-pool;
#     config = {
#       nodeClass.amiSelectorTerms = [ { alias = "al2023@v20261209"; } ];
#       nodePool.limits.cpu = "100";
#     };
#   };
#
# `nodeClass` is the EC2NodeClass `spec` and `nodePool` the NodePool `spec`,
# with upstream's field names. The package fills in what follows from the
# karpenter instance: the discovery tag of the subnets and security groups,
# the node role, the tags, and `nodeClassRef`.
#
# AWS side: Karpenter finds subnets and security groups by the tag
# `karpenter.sh/discovery = <cluster name>` unless the selector terms say
# otherwise. The node role needs an EKS access entry of type EC2_LINUX, or
# the nodes start and never join the cluster.
#
# Images: `amiSelectorTerms` has no default, because the choice decides when
# nodes are replaced. A pinned alias such as `al2023@v20261209` changes only
# with the cluster definition. With `@latest`, Karpenter replaces every node
# whenever AWS publishes an image, and the package warns.
#
# Disruption: Karpenter removes a node for these reasons, and each works
# differently with a pod's PodDisruptionBudget (which Kix creates for a
# workload at availability node or zone):
#   - Consolidation and drift (an outdated image or spec) respect
#     PodDisruptionBudgets, the pod annotation karpenter.sh/do-not-disrupt,
#     and `nodePool.disruption.budgets` (one node in ten by default).
#   - Expiry (`nodePool.template.spec.expireAfter`, 720h by default) ignores
#     `budgets`. Draining still respects PodDisruptionBudgets.
#   - `nodePool.template.spec.terminationGracePeriod` ends a drain after that
#     time and deletes the remaining pods whatever their budgets say. The
#     package leaves it unset, so a drain waits for as long as a budget
#     blocks it.
#   - Repair of broken nodes (feature gate NodeRepair on the karpenter
#     instance, off by default) also ends a drain after a time. A budget
#     limits repair only when its `reasons` include `Unhealthy`.
# A workload with one replica and no budget moves with a short interruption
# whenever its node goes.
#
# Deleting: Karpenter drains and terminates every node of a deleted NodePool,
# and Kubernetes keeps the NodePool until the last one is gone. A prune
# therefore deletes the NodePool and its instances, then the EC2NodeClass
# with its launch templates and instance profile, and only then a karpenter
# instance removed in the same deploy. Pods move to other nodes if there is
# room, and stay pending if not. Data on the nodes' local disks is lost, so
# Kix marks the NodePool `(holds data)`. A pod that cannot be evicted holds
# the deletion back, and the deploy names the object it waits for. Renaming
# the instance is a new pool and a deletion.
#
# `out`:
#   out.name          the NodePool's name, with its dependency.
#   out.nodeSelector  `{ "karpenter.sh/nodepool" = <name>; }`, for a workload
#                     that must run on this pool.
#
# Limits:
# - A static pool (`nodePool.replicas`) needs Karpenter's StaticCapacity
#   feature gate, and Kubernetes refuses to turn a dynamic pool into a static
#   one or back. Use a new instance name.
# - Kix cannot see the tags on subnets and security groups. A selector that
#   matches nothing leaves the EC2NodeClass not ready, and the deploy waits
#   and then reports the condition. For an IAM role or an alias version that
#   does not exist, the condition is Unknown, and only the controller's log
#   has the reason.
#
# root = the NodePool.

{
  scope,
  lib,
  kix,
}:

let
  name = scope.instanceName;
  tags = import ../karpenter/tags.nix { inherit lib; };

  freeform = lib.types.attrsOf lib.types.anything;

  karpenterOut =
    karpenter:
    if karpenter.out ? crds.NodePool then
      karpenter.out
    else
      scope.fail {
        dependency = "karpenter";
        message = "the `karpenter` dependency publishes no NodePool definition, as with an import.";
        fix = "Set `deps.karpenter = ref.<namespace>.<instance>` to an instance of packages.experimental.karpenter.";
      };

  # The operating system of a pool's nodes. Karpenter takes it from the image
  # family: `amiFamily`, or else the family in `alias`.
  osOf =
    nodeClass:
    let
      aliases = lib.concatMap (t: lib.optional (t ? alias) t.alias) nodeClass.amiSelectorTerms;
      family = lib.toLower (toString (nodeClass.amiFamily or (lib.concatStrings (lib.take 1 aliases))));
    in
    if lib.hasPrefix "windows" family then "windows" else "linux";

  # Return a pool's requirements, with a default for each of these keys that
  # they do not name. Karpenter reads a missing key as "any value", so without
  # the defaults a list of the user's own would also allow Spot instances and
  # other architectures.
  requirementsOf =
    config:
    let
      given = config.nodePool.template.spec.requirements;
      defaults = {
        "kubernetes.io/os" = osOf config.nodeClass;
        "kubernetes.io/arch" = "amd64";
        "karpenter.sh/capacity-type" = "on-demand";
      };
      missing = removeAttrs defaults (map (r: r.key or "") given);
    in
    given
    ++ lib.mapAttrsToList (key: value: {
      inherit key;
      operator = "In";
      values = [ value ];
    }) missing;

  # Whether a pool's requirements let the label `key` have `value`.
  allows =
    config: key: value:
    builtins.all (
      r:
      let
        listed = builtins.elem value (r.values or [ ]);
      in
      (r.key or "") != key
      || {
        In = listed;
        NotIn = !listed;
        DoesNotExist = false;
      }
      .${r.operator or ""} or true
    ) (requirementsOf config);
  allowsSpot = config: allows config "karpenter.sh/capacity-type" "spot";
in
{
  meta = {
    name = "karpenter-node-pool";
    description = "Karpenter node pool: the EC2 instances Karpenter may start, and when it may replace them";
    owner = "platform";
    scope = "cluster";
    lifecycle = "stateful"; # removing a pool terminates its instances
    warnings = {
      latestImage.description = "`nodeClass.amiSelectorTerms` follows the newest AMI, so Karpenter replaces nodes when AWS publishes one";
      spotWithoutQueue.description = "The pool allows Spot instances, and Karpenter reads no interruption queue";
    };
  };

  options = {
    nodeClass = lib.mkOption {
      description = "The `EC2NodeClass` spec, with upstream's field names. Fields not listed here, such as `blockDeviceMappings`, `kubelet`, or `userData`, are passed through.";
      type = lib.types.submodule {
        freeformType = freeform;
        options = {
          amiSelectorTerms = lib.mkOption {
            type = lib.types.nonEmptyListOf freeform;
            example = [ { alias = "al2023@v20261209"; } ];
            description = "Machine images for new nodes: an `alias` (`<family>@<version>`), `id`, `name`, `tags`, or `ssmParameter`. Pin a version. `@latest` replaces all nodes whenever AWS publishes an image.";
          };
          role = lib.mkOption {
            type = lib.types.nullOr lib.types.nonEmptyStr;
            default = null;
            description = "Name of the IAM role the nodes run as. Karpenter creates an instance profile for it. When null and `instanceProfile` is null too, the single entry of the karpenter instance's `nodeRoles` is used.";
          };
          instanceProfile = lib.mkOption {
            type = lib.types.nullOr lib.types.nonEmptyStr;
            default = null;
            description = "Name of an existing instance profile to use instead of `role`. Its role must be in the karpenter instance's `nodeRoles`.";
          };
          subnetSelectorTerms = lib.mkOption {
            type = lib.types.nullOr (lib.types.nonEmptyListOf freeform);
            default = null;
            defaultText = lib.literalMD "the tag `karpenter.sh/discovery` with the cluster's name";
            description = "Subnets for new nodes, by `tags` or `id`. Choose subnets in every availability zone the pool should use.";
          };
          securityGroupSelectorTerms = lib.mkOption {
            type = lib.types.nullOr (lib.types.nonEmptyListOf freeform);
            default = null;
            defaultText = lib.literalMD "the tag `karpenter.sh/discovery` with the cluster's name";
            description = "Security groups for new nodes, by `tags`, `id`, or `name`.";
          };
          tags = lib.mkOption {
            inherit (tags) type;
            default = { };
            description = "AWS tags for this pool's instances, volumes, network interfaces, launch templates, and instance profile, added to the karpenter instance's `tags`. A tag here replaces one with the same key.";
          };
        };
      };
    };

    nodePool = lib.mkOption {
      default = { };
      description = "The `NodePool` spec, with upstream's field names. Fields not listed here, such as `weight`, are passed through.";
      type = lib.types.submodule {
        freeformType = freeform;
        options = {
          limits = lib.mkOption {
            type = lib.types.attrsOf (lib.types.either lib.types.ints.unsigned lib.types.nonEmptyStr);
            default = { };
            example = {
              cpu = "100";
              memory = "400Gi";
            };
            description = "Most resources all nodes of the pool may have together. Karpenter adds no node beyond it. Required, because nothing else bounds the cost.";
          };
          disruption = lib.mkOption {
            type = freeform;
            default = { };
            example = {
              budgets = [
                { nodes = "10%"; }
                {
                  nodes = "0";
                  schedule = "0 8 * * mon-fri";
                  duration = "10h";
                }
              ];
            };
            description = "When Karpenter may replace or remove nodes: `consolidationPolicy`, `consolidateAfter`, and `budgets`. Without `consolidateAfter`, the package sets `1m`, as upstream's installation guide does.";
          };
          template = lib.mkOption {
            default = { };
            description = "Labels and annotations (`metadata`) and the `spec` of the nodes.";
            type = lib.types.submodule {
              freeformType = freeform;
              options.spec = lib.mkOption {
                default = { };
                description = "Node settings: `requirements`, `taints`, `startupTaints`, `expireAfter`, and `terminationGracePeriod`. The package sets `nodeClassRef`.";
                type = lib.types.submodule {
                  freeformType = freeform;
                  options.requirements = lib.mkOption {
                    type = lib.types.listOf freeform;
                    default = [
                      {
                        key = "karpenter.k8s.aws/instance-category";
                        operator = "In";
                        values = [
                          "c"
                          "m"
                          "r"
                        ];
                      }
                      {
                        key = "karpenter.k8s.aws/instance-generation";
                        operator = "Gt";
                        values = [ "2" ];
                      }
                    ];
                    description = "Which instances Karpenter may choose. The default allows categories c, m, and r from the third generation on. A list here replaces it. Without an entry for `kubernetes.io/os`, `kubernetes.io/arch`, or `karpenter.sh/capacity-type`, the package adds the operating system of the image, `amd64`, or `on-demand`.";
                  };
                };
              };
            };
          };
        };
      };
    };
  };

  assertions =
    { config, deps, ... }:
    let
      nodeRoles = deps.karpenter.out.nodeRoles or [ ];
      inherit (config.nodeClass) role instanceProfile;
    in
    [
      {
        assertion = config.nodePool.limits != { } || config.nodePool ? replicas;
        option = "nodePool.limits";
        message = "`nodePool.limits` is not set, so Karpenter could start any number of instances.";
        fix = "Set a limit, such as `nodePool.limits.cpu = \"100\";` for 100 vCPUs across the pool.";
      }
      {
        assertion = role == null || instanceProfile == null;
        option = "nodeClass.instanceProfile";
        message = "`nodeClass.role` and `nodeClass.instanceProfile` are both set. An EC2NodeClass takes only one of them.";
        fix = "Remove `nodeClass.role` to use the existing instance profile, or `nodeClass.instanceProfile` to let Karpenter create one.";
      }
      {
        assertion = role != null || instanceProfile != null || builtins.length nodeRoles == 1;
        option = "nodeClass.role";
        message = "`nodeClass.role` is not set, and the karpenter instance lists ${toString (builtins.length nodeRoles)} node roles.";
        fix = "Set `nodeClass.role` to one of: ${lib.concatStringsSep ", " nodeRoles}.";
      }
      {
        assertion = role == null || builtins.elem role nodeRoles;
        option = "nodeClass.role";
        message = "`nodeClass.role` is \"${toString role}\", which is not in the karpenter instance's `nodeRoles` (${lib.concatStringsSep ", " nodeRoles}). Its IAM policy lets it start nodes only with those roles.";
        fix = "Add \"${toString role}\" to `nodeRoles` on the karpenter instance and update the controller's IAM policy, or use a listed role.";
      }
      {
        assertion = !(config.nodePool.template.spec ? nodeClassRef);
        option = "nodePool.template.spec.nodeClassRef";
        message = "`nodePool.template.spec.nodeClassRef` is set, but this instance creates its own EC2NodeClass from `nodeClass`.";
        fix = "Remove `nodeClassRef`, and describe the class in `nodeClass`.";
      }
      {
        assertion = allows config "kubernetes.io/os" (osOf config.nodeClass);
        option = "nodePool.template.spec.requirements";
        message = "The pool's machine image runs ${osOf config.nodeClass}, but the requirements do not allow `kubernetes.io/os` to be `${osOf config.nodeClass}`. Karpenter would never start a node for this pool.";
        fix = "Remove the requirement on `kubernetes.io/os`, or choose another image in `nodeClass`.";
      }
      (tags.assertion "nodeClass.tags" config.nodeClass.tags)
    ];

  warnings =
    { config, deps, ... }:
    lib.optional
      (builtins.any (
        t: lib.hasSuffix "@latest" (toString (t.alias or ""))
      ) config.nodeClass.amiSelectorTerms)
      {
        rule = "latestImage";
        message = "`nodeClass.amiSelectorTerms` uses `@latest`. Whenever AWS publishes an image, Karpenter replaces every node of this pool, without a deploy.";
        fix =
          if osOf config.nodeClass == "windows" then
            "Karpenter accepts no other version in a Windows `alias`. Select the image by `id` or `name`, set `nodeClass.amiFamily`, and change the image when you want new nodes."
          else
            "Pin a version, such as `al2023@v20261209`, and change it when you want new nodes.";
      }
    ++ lib.optional (allowsSpot config && (deps.karpenter.out.interruptionQueue or null) == null) {
      rule = "spotWithoutQueue";
      message = "The pool allows Spot instances, but the karpenter instance has no `interruptionQueue`. When AWS takes back a Spot instance, its pods stop without being drained.";
      fix = "Create the SQS queue and EventBridge rules, and set `interruptionQueue` on the karpenter instance, or remove `spot` from the requirements.";
    };

  build =
    {
      self,
      config,
      karpenter,
      ...
    }:
    let
      controller = karpenterOut karpenter;
      inherit (config) nodeClass nodePool;

      discovery = [ { tags."karpenter.sh/discovery" = controller.clusterName; } ];
      orDiscovery = terms: if terms == null then discovery else terms;

      identity =
        if nodeClass.instanceProfile != null then
          { inherit (nodeClass) instanceProfile; }
        else if nodeClass.role != null then
          { inherit (nodeClass) role; }
        else
          { role = builtins.head controller.nodeRoles; };

      allTags = controller.tags // nodeClass.tags;
    in
    {
      nodeClass = scope.mkCR controller.crds.EC2NodeClass {
        inherit name;
        spec =
          removeAttrs nodeClass [
            "role"
            "instanceProfile"
            "tags"
          ]
          // identity
          // {
            subnetSelectorTerms = orDiscovery nodeClass.subnetSelectorTerms;
            securityGroupSelectorTerms = orDiscovery nodeClass.securityGroupSelectorTerms;
          }
          // lib.optionalAttrs (allTags != { }) { tags = allTags; };
      };

      nodePool = scope.mkCR controller.crds.NodePool {
        inherit name;
        spec =
          removeAttrs nodePool [ "limits" ]
          // lib.optionalAttrs (nodePool.limits != { }) { inherit (nodePool) limits; }
          // {
            disruption = {
              consolidateAfter = "1m";
            }
            // nodePool.disruption;
            template = nodePool.template // {
              spec = nodePool.template.spec // {
                requirements = requirementsOf config;
                nodeClassRef = {
                  group = "karpenter.k8s.aws";
                  kind = "EC2NodeClass";
                  name = self.nodeClass.out.name;
                };
              };
            };
          };
      };

      root = {
        resource = self.nodePool;
        out.nodeSelector."karpenter.sh/nodepool" = self.nodePool.out.name;
      };
    };
}
