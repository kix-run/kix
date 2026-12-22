+++
kind = "silent"
packages = ["experimental/datadog-agent"]
+++
Datadog Agent 7.87.0 skips a check or log configuration that reads an Agent credential through `%%env_...%%`, such as `%%env_DD_API_KEY%%` in an `ad.datadoghq.com` annotation. The deploy succeeds, and only an error in the Agent's log (`envvar DD_API_KEY is not allowed in check configs`) shows that the check or log collection no longer runs. Before you upgrade `datadog-agent`, search your `ad.datadoghq.com` annotations for `%%env_DD_`. To keep such a configuration working, add `DD_AD_ALLOWED_ENV_VARS` to `extraSpec.override.nodeAgent.env`, with the names of all the variables your configurations read, separated by spaces (such as `DD_API_KEY DD_SITE`). The Agent then rejects every variable that is not in the list, and any pod's annotations can read the variables that are.
