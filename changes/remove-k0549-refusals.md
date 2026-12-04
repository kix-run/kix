+++
kind = "changed"
library = ["packages", "kix.contracts.oidcProvider", "kix.contracts.otlpEndpoint", "kix.modules.monitoring"]
+++
Clusters and packages that already build on Kix 0.10 or later need no changes. Kix removed the `[K0549]` migration errors for the packages, contracts, and module that became experimental in Kix 0.10. Their old names (`packages.<name>`, `kix.contracts.oidcProvider`, `kix.contracts.otlpEndpoint`, and `kix.modules.monitoring`) now fail with `attribute '<name>' missing`. Use `packages.experimental.<name>`, `kix.contracts.experimental.oidcProvider`, `kix.contracts.experimental.otlpEndpoint`, or `kix.modules.experimental.monitoring` instead. With `availablePackages = packages`, a dependency that only one of those packages provides now fails as a missing dependency instead of `[K0549]`. Declare an instance under `instances`, or add the package to `availablePackages`: `availablePackages = packages // { inherit (packages.experimental) <name>; };`.
