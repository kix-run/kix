+++
kind = "note"
packages = ["experimental/stackgres-database"]
+++
`experimental/stackgres-database` uses a newer build of `docker.io/library/postgres:18.7-alpine`. The version is the same. The first deploy after the upgrade replaces the pods, or runs the Jobs again, that use it. If you mirror images, add `docker.io/library/postgres:18.7-alpine@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5` to your registry.
