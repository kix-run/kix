+++
kind = "changed"
packages = ["experimental/datadog-agent"]
+++
With Datadog Agent 7.87.0, the node agents in `datadog-agent` use the jemalloc memory allocator, which upstream turned on to reduce memory fragmentation. The Agent adds the tags `git.commit.sha` and `git.repository_url` to a container's data when its image has the `org.opencontainers.image.revision` and `org.opencontainers.image.source` annotations. Kix now warns when `k8sVersion` is newer than 1.37, the newest Kubernetes version upstream tests the Agent on.
