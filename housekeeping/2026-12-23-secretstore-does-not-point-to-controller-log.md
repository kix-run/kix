# 2026-12-23 · `kix deploy` · When AWS refuses a SecretStore's credentials, the deploy shows only "unable to validate store" and does not point to the controller's log.

Neither the condition of the SecretStore nor an event gives AWS's reason, such
as a missing role or a trust policy that does not match. Only the log of the
external-secrets controller has it. Seen on a live EKS cluster. This has the
same cause as `2026-12-22-unexplained-condition-does-not-point-to-controller-log.md`,
which describes it for Karpenter: Kix knows which Deployment runs the
controller, and the failure does not name it.
