+++
kind = "fixed"
packages = ["experimental/datadog-operator", "experimental/datadog-agent"]
+++
The node agents in `datadog-agent` no longer log `failed to get services` with a missing `sysprobe.sock` once a minute. Datadog Operator 1.33.0 now turns service discovery off in the Agent when the DatadogAgent leaves it off, which is the default in `datadog-agent`.
