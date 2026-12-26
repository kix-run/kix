+++
kind = "silent"
packages = ["experimental/keda"]
+++
KEDA 2.21.2 changes two trigger settings, and Kix reports neither, because the operator checks them only when it reads a trigger. Before you upgrade `keda`, remove `allowAllFiles=true` from the `connectionString` of every MySQL trigger. KEDA 2.21.2 refuses it with "mysql connectionString must not set 'allowAllFiles': local file access is not permitted", the ScaledObject or ScaledJob stops scaling, and no setting allows it again. If the `keda` instance sets `KEDA_RESTRICT_SECRET_ACCESS=true` in `env`, the operator now reads Secrets only for a ClusterTriggerAuthentication or for a TriggerAuthentication in KEDA's own namespace. Replace each TriggerAuthentication in another namespace that names a Secret with a ClusterTriggerAuthentication before you upgrade, as upstream's documentation at keda.sh/docs/2.21/operate/cluster/#restrict-secret-access describes. To go back, deploy the previous Kix release, which runs KEDA 2.21.1 again.
