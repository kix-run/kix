+++
kind = "security"
packages = ["experimental/datadog-agent"]
+++
`datadog-agent` moves to Datadog Agent 7.87.0 and Datadog Cluster Agent 7.87.0, from 7.86.2. A pod's Autodiscovery annotations can no longer read the Agent's own credentials, unless you list them in `DD_AD_ALLOWED_ENV_VARS`: the Agent rejects a check or log configuration that uses `%%env_DD_API_KEY%%`, `%%env_DD_CLUSTER_AGENT_AUTH_TOKEN%%`, or another variable that holds an Agent credential. Before this release, anyone who could annotate a pod could make the Agent send the Datadog API key to an address they chose. The Cluster Agent also no longer runs internal API endpoints for a caller that has only the Cluster Agent token. It answered such a request to `/stop` with status 403, but still stopped. Upstream names no CVE for either fix.
