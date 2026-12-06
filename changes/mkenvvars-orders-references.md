+++
kind = "silent"
library = ["kix.mkEnvVars", "kix.mkEnv", "kix.options.env"]
+++
If an `env` value uses `$(NAME)` to refer to another variable that sorts after it by name, check the container after upgrading: Kubernetes now expands the reference, where before the container got the literal text `$(NAME)`. `kix.mkEnvVars`, `kix.mkEnv`, and the `env` option of packages still list variables by name, except that a variable now comes after the variables it refers to, because Kubernetes expands a reference only to a variable earlier in the list. The first deploy after upgrading restarts the pods whose variable order changes. No package in Kix depends on the old order, so their pods do not restart.
