+++
kind = "error"
packages = ["experimental/vaultwarden"]
id = "K8335"
permanent = true
+++
Set `env.SIGNUPS_ALLOWED` in `vaultwarden` to `"true"` or `"false"` if it holds a value that Vaultwarden cannot read as a boolean, such as `"off"`. The build now refuses such a value. Before, Vaultwarden logged an error and ignored it, and its own default for this setting is `true` (sign-ups allowed). If your definition had such a value, sign-ups may have been open, so check the server for accounts you do not expect. Vaultwarden also reads `t`, `yes`, `y`, `1`, `f`, `no`, `n`, and `0`, in upper or lower case. The build does not check a `valueFrom` source or a value with a `$(NAME)` reference.
