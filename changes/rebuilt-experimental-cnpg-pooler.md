+++
kind = "note"
packages = ["experimental/cnpg-pooler"]
+++
`experimental/cnpg-pooler` uses a newer build of `ghcr.io/cloudnative-pg/pgbouncer:1.26.2`. The version is the same. The first deploy after the upgrade replaces the pods, or runs the Jobs again, that use it. If you mirror images, add `ghcr.io/cloudnative-pg/pgbouncer:1.26.2@sha256:8de393efefa500815547af9008474a8af5ae7b1d50ef2197a027443c345d7b28` to your registry.
