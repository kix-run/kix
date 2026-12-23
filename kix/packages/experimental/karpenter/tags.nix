# The AWS tags a user may set on what Karpenter creates. The karpenter and
# karpenter-node-pool packages share this type.
{ lib }:

let
  # Karpenter writes these keys itself and refuses an EC2NodeClass that sets
  # one (RestrictedTagPatterns in pkg/apis/v1/labels.go upstream).
  isReserved =
    key:
    builtins.elem key [
      "eks:eks-cluster-name"
      "karpenter.sh/nodepool"
      "karpenter.sh/nodeclaim"
      "karpenter.k8s.aws/ec2nodeclass"
    ]
    || lib.hasPrefix "kubernetes.io/cluster/" key;
  reserved = tags: builtins.filter isReserved (builtins.attrNames tags);
in
{
  type = lib.types.attrsOf lib.types.str;

  # Return the assertion that `tags`, the value of option `option`, sets no
  # key Karpenter reserves.
  assertion = option: tags: {
    assertion = reserved tags == [ ];
    inherit option;
    message = "`${option}` sets ${lib.concatStringsSep ", " (reserved tags)}. Karpenter writes these tags itself and refuses a node class that sets them.";
    fix = "Remove ${lib.concatStringsSep ", " (reserved tags)} from `${option}`.";
  };
}
