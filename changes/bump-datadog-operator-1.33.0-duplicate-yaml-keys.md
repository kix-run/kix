+++
kind = "silent"
packages = ["experimental/datadog-operator", "experimental/datadog-agent"]
+++
Datadog Operator 1.33.0 rejects YAML that sets the same key twice in one mapping, which 1.32.0 accepted. This applies to Agent configuration you write as a YAML string in `extraSpec` of `datadog-agent`: `configData` in `customConfigurations`, in a feature's `conf`, in `features.cspm.customBenchmarks`, or in `features.cws.customPolicies`, and the files in `extraConfd.configDataMap`. If one of them repeats a key, the deploy succeeds and the agents keep running, but the operator stops applying changes to them, including later ones. Before you upgrade, remove repeated keys from those strings. To check after you upgrade, run `kubectl get datadogagents.datadoghq.com -A -o yaml` and look for a `DatadogAgentInternalReconcileError` condition, whose message names the repeated key and its line.
