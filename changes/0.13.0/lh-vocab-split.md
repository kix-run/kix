+++
kind = "error"
library = ["kix.mkEnv", "kix.envRefs", "kix.envOrder", "kix.gatewayPathType"]
id = "K0603"
remove-in = "0.14"
removed = true
+++
In custom packages, replace `kix.mkEnv attrs list` with `kix.mkEnvVars attrs ++ list`, and remove any uses of `kix.envRefs`, `kix.envOrder`, and `kix.gatewayPathType`. `kix.mkEnv` was removed from packages and is now available only in cluster definitions, where it creates instances for an environment. `kix.envRefs`, `kix.envOrder`, and `kix.gatewayPathType` were internal Kix library helpers with no replacement. Any package that uses one of these four names fails the build with `[K0603]`.
