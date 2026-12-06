+++
kind = "silent"
library = ["kix.mkEnvVars", "kix.mkEnv", "kix.options.env"]
+++
Check any environment variable in `kix.mkEnvVars`, `kix.mkEnv`, or a package's `env` option that uses `$(NAME)` to reference another variable whose name comes later alphabetically. Kubernetes expands `$(NAME)` only when `NAME` appears earlier in a container's `env` list. Because `kix.mkEnvVars` previously sorted variables strictly by name, a reference to a later name stayed literal text. Kix now places each variable after any variables it references with `$(NAME)` (keeping alphabetical order otherwise), so Kubernetes expands the reference. Write `$$(NAME)` if a container needs the literal text `$(NAME)`. On the first deploy after upgrading, pods restart only when their `env` order changes. Built-in packages already listed referenced variables first, so their pods do not restart unless your `env` settings reorder a container's variables.
