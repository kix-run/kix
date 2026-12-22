+++
kind = "error"
id = "K5908"
permanent = true
packages = ["experimental/immich"]
+++
Upgrade the `vchord` (VectorChord) extension in the Immich database to 0.4 or later, and below 2, before you upgrade `immich`. Immich 4.0.1 does not start with `vchord` 0.3, which Immich 3.4.3 accepted. When the database states its `vchord` version, Kix refuses an older one with `[K5908]` at build time. With `stackgres-database`, the bootstrap Job refuses it during the deploy. If your own PostgreSQL server uses `vector` (pgvector) without `vchord`, upgrade `vector` to 0.7 or later first. Kix does not check that version, and Immich 4.0.1 does not start with an older one.
