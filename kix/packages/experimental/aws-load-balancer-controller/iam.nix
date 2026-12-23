# Return upstream's IAM policy (iam/) for one cluster, as an attribute set
# from policy name to policy document, which `out.iamPolicies` publishes.
{ lib }:

{
  # The controller's IAM role. Its ARN gives the partition.
  roleArn,
  region,
  vpcId,
  # The scope's `fail`.
  fail,
}:

let
  # arn:<partition>:iam::<account>:role/<name>
  arn = lib.splitString ":" roleArn;
  partition = builtins.elemAt arn 1;

  # Upstream publishes one document per AWS partition
  # (docs/install/iam_policy*.json).
  files = {
    aws = ./iam/iam_policy.json;
    aws-cn = ./iam/iam_policy_cn.json;
    aws-eusc = ./iam/iam_policy_eusc.json;
    aws-iso = ./iam/iam_policy_iso.json;
    aws-iso-b = ./iam/iam_policy_isob.json;
    aws-iso-e = ./iam/iam_policy_isoe.json;
    aws-iso-f = ./iam/iam_policy_isof.json;
    aws-us-gov = ./iam/iam_policy_us-gov.json;
  };
  file =
    files.${partition} or (fail {
      dependency = "controllerIdentity";
      message = "The role ARN ${roleArn} is in AWS partition ${partition}, for which the AWS Load Balancer Controller publishes no IAM policy.";
      fix = "Use a role in one of the partitions ${lib.concatStringsSep ", " (builtins.attrNames files)}.";
    });
  policy = builtins.fromJSON (builtins.readFile file);

  # One statement lets the controller open and close ports on every security
  # group of the account. Upstream recommends limiting it to the cluster's
  # VPC (docs/deploy/installation.md, "Configure IAM").
  isOpenSecurityGroupRule =
    s:
    s.Resource == "*"
    && !(s ? Condition)
    && builtins.elem "ec2:AuthorizeSecurityGroupIngress" (lib.toList s.Action);
  inVpc =
    s:
    s
    // {
      # The account is open, because a VPC shared from another account has
      # that account in its ARN. A VPC ID exists only once.
      Condition.ArnLike."ec2:Vpc" = "arn:${partition}:ec2:${region}:*:vpc/${vpcId}";
    };
in
{
  load-balancer-controller = policy // {
    Statement = map (s: if isOpenSecurityGroupRule s then inVpc s else s) policy.Statement;
  };
}
