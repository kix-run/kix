# 2026-12-29 · `kix/packages/experimental/percona-mongodb-cluster/default.nix` · Backups of `percona-mongodb-cluster` are set up with six settings where `mariadb-cluster` needs one dependency.

`mariadb-cluster` takes the `s3Bucket` contract, which carries the address, the bucket, the region, and the key. `percona-mongodb-cluster` takes `endpointService`, `storageCredentials`, and four options (`destinationPath`, `region`, `endpointUrl`, `endpointScheme`), and has its own checks that they fit together. It also reads `endpointService.raw.root`, although a package should read only `out`.

Taking the contract removes about 120 lines. Users must change their settings, so it needs an `error` record.
