+++
kind = "note"
packages = ["experimental/vaultwarden"]
+++
`experimental/vaultwarden` uses a newer build of `docker.io/library/busybox:1.38.0`. The version is the same. The first deploy after the upgrade replaces the pods, or runs the Jobs again, that use it. If you mirror images, add `docker.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5` to your registry.
