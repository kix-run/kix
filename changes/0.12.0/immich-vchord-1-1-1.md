+++
kind = "silent"
packages = ["experimental/immich"]
+++
If you run `experimental/immich` with an existing StackGres database, deploying leaves the `vchord` (VectorChord) extension on 0.5.3. Complete three steps after deploying to update `vchord` to 1.1.1. First, restart the PostgreSQL cluster (for example, with an `SGDbOps` of type `restart`) so PostgreSQL loads the new library. Second, run `ALTER EXTENSION vchord UPDATE;` in the Immich database as the `postgres` superuser, because the Immich database user does not own the extension. Third, restart the `<instance>-server` Deployment (`immich-server` when the instance is named `immich`) so Immich checks whether its vector indexes need rebuilding. New Immich databases need no extra steps. `experimental/immich` no longer pins `vchord` 0.5.3 and instead accepts any version at least 0.3 and below 2, matching Immich 3.4.2. `experimental/stackgres-operator` 1.19.7 now offers `vchord` 1.1.1 and no longer offers 0.5.3.
