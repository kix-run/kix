+++
kind = "changed"
library = ["packages", "kix.contracts.oidcProvider", "kix.contracts.otlpEndpoint", "kix.modules.monitoring"]
+++
The old stable names of the packages, contracts, and module that became experimental in 0.10 no longer fail with `[K0549]` and a hint that gives the new name. They now fail like any other unknown name. Write `packages.experimental.<name>`, `kix.contracts.experimental.oidcProvider`, `kix.contracts.experimental.otlpEndpoint`, and `kix.modules.experimental.monitoring`. With `availablePackages = packages`, a dependency that only one of these packages can provide is now reported as a missing dependency. Add the package by name, as in `availablePackages = packages // { inherit (packages.experimental) <name>; };`.
