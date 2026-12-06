+++
kind = "error"
id = "K7105"
library = ["kix.mkEnvVars", "kix.mkEnv", "kix.options.env"]
+++
If the build fails with `[K7105]`, remove the `$(NAME)` reference that closes the cycle among the environment variables it names. If a value needs the literal text `$(NAME)`, write `$$(NAME)`. Kix now refuses environment variables that refer to each other in a cycle, including a variable that refers to itself, such as `PATH = "/x:$(PATH)"`. Kubernetes expands a reference only to a variable listed earlier, so no order expands every reference in a cycle, and before this change at least one of them silently kept the literal text.
