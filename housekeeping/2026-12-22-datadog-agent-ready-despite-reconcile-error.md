# 2026-12-22 · `kix/packages/experimental/datadog-agent` · A deploy succeeds when the Datadog Operator refuses the DatadogAgent.

With a repeated YAML key in `extraConfd.configDataMap`, Datadog Operator 1.33.0 applied nothing and set the condition `DatadogAgentInternalReconcileError` on the DatadogAgent. `kix deploy` still exited 0, because the readiness check reads only the state of the running agents, which kept their old configuration. The user learns of it only from the DatadogAgent's status or the operator's log. Look at the readiness the package declares on the DatadogAgent.
