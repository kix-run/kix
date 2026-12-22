+++
kind = "silent"
packages = ["experimental/datadog-agent"]
+++
The trace agent in Datadog Agent 7.87.0 ignores `DD_APM_REPLACE_TAGS` rules named `env`, and rules named `*` no longer change a span's `env` tag. Traces then arrive in Datadog under the `env` the application sent. If you set `DD_APM_REPLACE_TAGS` through `extraSpec` in `datadog-agent` to change `env`, set the right `env` in each application's tracer before you upgrade, for example with `DD_ENV`.
