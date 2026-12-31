+++
kind = "note"
packages = ["cnpg-cluster"]
+++
`cnpg-cluster` uses a newer build of `ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie`. The version is the same. The first deploy after the upgrade replaces the pods, or runs the Jobs again, that use it. If you mirror images, add `ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:2c01920338218c98ca3187ab7a7af35e2398dce8cfda934c37defffbb602843c` to your registry.
