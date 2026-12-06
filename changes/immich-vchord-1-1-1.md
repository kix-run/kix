+++
kind = "silent"
packages = ["experimental/immich"]
+++
`experimental/immich` now requires the `vchord` (VectorChord) extension at version 1.1.1 instead of 0.5.3. The StackGres operator that `experimental/stackgres-operator` installs no longer offers vchord 0.5.3, so it refused to reconcile any `SGCluster` that asked for it, and a new Immich database never started. Immich 3.4.2 supports VectorChord from 0.3 up to, but not including, 2. On an existing Immich database, the deploy only changes the version that StackGres installs. Then do these steps: restart the PostgreSQL cluster, for example with an `SGDbOps` of type `restart`, so PostgreSQL loads the new library; run `ALTER EXTENSION vchord UPDATE;` as the `postgres` superuser in the Immich database, because the Immich database user does not own the extension and cannot update it; and restart the `immich-server` Deployment so Immich checks whether its vector indexes need rebuilding.
