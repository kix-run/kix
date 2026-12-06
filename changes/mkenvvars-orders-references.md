+++
kind = "silent"
library = ["kix.mkEnvVars", "kix.mkEnv", "kix.options.env"]
+++
Check any environment variable in a package's `env` option, `kix.mkEnvVars`, or `kix.mkEnv` whose value contains `$(NAME)` for another variable later in the alphabet, and write `$$(NAME)` if the container needs the literal text `$(NAME)`. Kix now places each variable after any variables in the same set that it references with `$(NAME)` (keeping alphabetical order otherwise), so Kubernetes expands the reference. Previously, `kix.mkEnvVars` sorted strictly by name. Because Kubernetes expands `$(NAME)` only when `NAME` appears earlier in a container's `env` list, references to later names stayed literal text. On the first deploy after upgrading, pods restart only when their `env` order changes. Built-in packages already listed referenced variables first, so their pods do not restart unless your `env` settings change a container's variable order.
