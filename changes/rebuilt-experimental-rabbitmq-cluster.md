+++
kind = "note"
packages = ["experimental/rabbitmq-cluster"]
+++
`experimental/rabbitmq-cluster` uses a newer build of `docker.io/library/rabbitmq:4.4.2-management`. The version is the same. The first deploy after the upgrade replaces the pods, or runs the Jobs again, that use it. If you mirror images, add `docker.io/library/rabbitmq:4.4.2-management@sha256:bd8ae0ca680050c08d3497cbb1a95b486257d3c1266baf0f67cbbf42c3742f14` to your registry.
