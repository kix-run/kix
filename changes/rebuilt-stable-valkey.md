+++
kind = "note"
packages = ["valkey"]
+++
`valkey` uses a newer build of `docker.io/valkey/valkey:9.2.2`. The version is the same. The first deploy after the upgrade replaces the pods, or runs the Jobs again, that use it. If you mirror images, add `docker.io/valkey/valkey:9.2.2@sha256:4f4df4329a2987d49cc51196136f523cbba2f8bd331cca23a7d85ca058e2d28d` to your registry.
