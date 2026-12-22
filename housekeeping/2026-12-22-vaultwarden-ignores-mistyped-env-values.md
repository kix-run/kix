# 2026-12-22 · `packages/experimental/vaultwarden` · A mistyped boolean or number in `env` falls back to Vaultwarden's default, which can open sign-ups.

Vaultwarden 1.38.0 logs `[ERROR] ... is ignored, the default is used instead` for a value of the wrong type and keeps starting (`src/util.rs`, `get_env` and `get_env_bool`). Its default for `SIGNUPS_ALLOWED` is `true`, so `env.SIGNUPS_ALLOWED = "off"` replaces the package's `"false"` and lets anyone register. Kix passes the value through with no error.

The 0.10.0 section of `CHANGELOG.md` says that Vaultwarden stops at startup when a setting has an invalid value, such as a negative number. That holds only for values of the right type that fail validation, such as `LOGIN_RATELIMIT_SECONDS = "0"`.
