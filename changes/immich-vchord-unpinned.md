+++
kind = "fixed"
packages = ["experimental/immich", "experimental/db-operator-database"]
+++
`experimental/immich` now asks for the `vchord` (VectorChord) extension without a version. The StackGres operator offers only the newest version of each extension, so the previous pin would have stopped every database on the PostgreSQL cluster from starting at the next VectorChord release. Immich checks the installed version against the range it supports when it starts. `experimental/immich` now also works with `experimental/db-operator-database`, which accepts only extensions without a version. Existing clusters keep vchord 1.1.1 and need no action.
