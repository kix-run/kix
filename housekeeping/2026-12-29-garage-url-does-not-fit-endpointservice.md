# 2026-12-29 · `kix/packages/experimental/garage/default.nix` · `garage` cannot be the `endpointService` of `cnpg-cluster`, `tempo`, or `stackgres-object-storage`.

These three packages call `endpointService.out.url` as a function that takes a scheme or a port, as a Service publishes it. `garage` publishes `out.url` as finished text. The build then stops with Nix's "attempt to call something which is not a function", which names neither the dependency nor a fix. (The type of `out.url` was checked in `clusters/test-garage.nix`; the call was read, not tried.)

`ROADMAP.md` plans to move `tempo` and `stackgres-object-storage` to the `s3Bucket` contract, which `garage-bucket` publishes. That solves it for both. Until then the three packages can accept both forms, as `percona-mongodb-cluster` does (`builtins.isFunction url`).
