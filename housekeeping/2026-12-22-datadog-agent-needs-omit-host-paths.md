# 2026-12-22 · `kix/packages/experimental/datadog-agent` · The package does not declare every host path the node agents mount.

`scope.createdPods` lists `/proc`, `/sys/fs/cgroup`, `/var/log/pods`, and `/var/run`, whatever the options are. A user who approves the instance's `createdPods.hostPath` is not told about the other paths. On kind, the DaemonSet that Datadog Operator 1.33.0 creates for Agent 7.87.0 mounts:

- always, read-only: `/proc`, `/sys/fs/cgroup`, `/var/run`, and `/etc/os-release` (not declared).
- while `features.processDiscovery` is on (the operator's default, which only `extraSpec` can turn off), read-only: `/etc/passwd` (not declared).
- only with `logs.enabled`, read-only: `/var/log/pods` (declared even with logs off), and `/var/log/containers` and `/var/lib/docker/containers` (not declared).
- only with `logs.enabled`, writable: `/var/lib/datadog-agent/logs`, for the log read positions (not declared).

Features turned on through `extraSpec` can mount more. Those were not compared.

`scope.createdPods` cannot declare the writable path as writable (`2026-12-22-created-pods-host-path-always-read-only.md`). Any correction changes what every `datadog-agent` instance has to approve, so making it in two steps makes users edit `approve` twice.
