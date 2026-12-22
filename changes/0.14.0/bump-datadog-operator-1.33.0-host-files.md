+++
kind = "changed"
packages = ["experimental/datadog-operator", "experimental/datadog-agent"]
+++
With Datadog Operator 1.33.0, the node agents in `datadog-agent` mount the node's `/etc/os-release` and report the node's operating system in Datadog. Before, they reported the operating system of the Agent image, such as Ubuntu 24.04. Datadog filters and monitors that use a host's operating system can match different hosts after you upgrade. The node's `/etc/passwd` moves from `/etc/passwd` to `/host/etc/passwd` in the agent container.
