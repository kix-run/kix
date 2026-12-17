+++
kind = "error"
id = "K7105"
library = ["kix.mkEnvVars", "kix.mkEnv", "kix.options.env"]
permanent = true
+++
If a build fails with `[K7105]`, remove a `$(NAME)` reference to break the reported cycle, or write `$$(NAME)` to keep the literal text `$(NAME)`. Kix now stops the build when environment variables in a package's `env` option, `kix.mkEnvVars`, or `kix.mkEnv` reference each other in a cycle, or when a variable references itself (such as `PATH = "/x:$(PATH)"`). Kubernetes expands `$(NAME)` only when `NAME` appears earlier in a container's `env` list, so a cycle always left at least one `$(NAME)` reference as literal text.
