+++
kind = "security"
packages = ["experimental/datadog-agent"]
+++
`datadog-agent` moves to Datadog Agent 7.86.2 and Datadog Cluster Agent 7.86.2, from 7.86.1. Upstream redacts secrets from container image layer history in the output of `agent workload-list` and in the `workload-list.log` file of flares. Before this release, build arguments and `ENV` variables with sensitive names, such as `GITHUB_TOKEN`, and PEM private keys appeared there in plain text. Upstream names no CVE for this fix.
