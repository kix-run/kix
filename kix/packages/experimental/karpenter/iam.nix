# Fill in upstream's IAM policies (iam/) for one cluster. Return an attribute
# set from policy name to policy document, which `out.iamPolicies` publishes.
#
# Upstream splits the permissions into several managed policies, because one
# managed policy holds at most 6144 characters. The split is kept here.
{ lib }:

{
  # The controller's IAM role. Its ARN gives the partition and the account.
  roleArn,
  clusterName,
  region,
  # Names of the IAM roles that nodes run as.
  nodeRoles,
  # Name of the SQS queue, or null.
  interruptionQueue,
  zonalShift,
}:

let
  # arn:<partition>:iam::<account>:role/<name>
  arn = lib.splitString ":" roleArn;
  partition = builtins.elemAt arn 1;
  account = builtins.elemAt arn 4;

  fill =
    file:
    builtins.fromJSON (
      builtins.replaceStrings
        [
          "\${AWS::Partition}"
          "\${AWS::Region}"
          "\${AWS::AccountId}"
          "\${ClusterName}"
          "\${KarpenterInterruptionQueue.Arn}"
        ]
        [
          partition
          region
          account
          clusterName
          "arn:${partition}:sqs:${region}:${account}:${toString interruptionQueue}"
        ]
        (builtins.readFile (./iam + "/${file}.json"))
    );

  # One role per cluster is all upstream's template passes. Here the
  # statement lists every node role.
  withNodeRoles =
    policy:
    policy
    // {
      Statement = map (
        s:
        if s.Resource == "\${KarpenterNodeRole.Arn}" then
          s // { Resource = map (role: "arn:${partition}:iam::${account}:role/${role}") nodeRoles; }
        else
          s
      ) policy.Statement;
    };
in
{
  node-lifecycle = fill "node-lifecycle";
  iam-integration = withNodeRoles (fill "iam-integration");
  eks-integration = fill "eks-integration";
  resource-discovery = fill "resource-discovery";
}
// lib.optionalAttrs (interruptionQueue != null) { interruption = fill "interruption"; }
// lib.optionalAttrs zonalShift { zonal-shift = fill "zonal-shift"; }
