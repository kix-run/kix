# 2026-12-22 · `packages/experimental/vaultwarden` · A mistyped `env.INVITATIONS_ALLOWED` leaves invitations on.

Vaultwarden 1.38.0 ignores a boolean it cannot read and uses its own default, which is `true` for this setting (`get_env_bool` in `src/util.rs`). So `env.INVITATIONS_ALLOWED = "off"` builds, and organization admins can still invite people who have no account. The build refuses such a value only for `SIGNUPS_ALLOWED` (`[K8335]`), the one setting where the package's default is safer than Vaultwarden's. Other booleans in `env` have the same problem.
