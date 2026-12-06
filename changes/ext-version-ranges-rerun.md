+++
kind = "note"
packages = ["experimental/immich", "experimental/stackgres-database"]
+++
The first deploy after the upgrade runs the bootstrap Job of every `stackgres-database` again, and the `SGCluster` behind an `immich` database no longer names `vchord` version `1.1.1`. The operator keeps the installed version, so no action is needed.
