# 2026-09-28 · `kix/lib/eval/instance.nix` · `kix.run/inverse-deps` names a dependency's PackageInstance.

The `immich-db` PackageInstance in `cluster-ludo-kind` carries `kix.run/inverse-deps: PackageInstance/postgres`. The only PackageInstance named `postgres` is the stackgres-cluster instance that `immich-db` depends on (`data/postgres-packageinstance.yaml`), so the annotation lists a forward dependency as an inverse one. The same shape appears for `harbor-db` in `cluster-harbor`.

Note, 2026-12-04: leaving the import markers out of the annotation was
tried and backed out. The wiring check in `kix/pi-checks.nix` reads the
same list and reports each marker as "not referenced by its
PackageInstance or its dependencies", in almost every test cluster. The
list has two readers that want different things, so a fix has to give
the check its own source first.
