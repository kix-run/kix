+++
kind = "silent"
packages = ["experimental/datadog-agent"]
+++
The trace agent in Datadog Agent 7.87.0 ignores tag replacement rules (`DD_APM_REPLACE_TAGS` or `apm_config.replace_tags`) named `env`, and rules named `*` no longer change a span's `env` tag. Traces then arrive in Datadog with the `env` they had before the rule. If you set such a rule through `extraSpec` in `datadog-agent` to change `env`, set the right `env` in each application's tracer before you upgrade, for example with `DD_ENV`.
