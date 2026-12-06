+++
kind = "note"
packages = ["experimental/immich", "experimental/stackgres-database"]
+++
No action is needed. On the first deploy after upgrading, Kix runs the bootstrap `Job` of every `stackgres-database` instance once, and updates any `SGCluster` serving an `immich` database to remove the pinned `vchord` version `0.5.3` from `spec.postgres.extensions`. The StackGres operator keeps the currently installed `vchord` version.
