# 2026-12-22 · `kix/packages/experimental/immich` · The package writes the OIDC client and mail login into a copy of the config file, which Immich 4 no longer needs.

At start, a node script copies the config file to a memory-backed volume and
adds `oauth.clientId`, `oauth.clientSecret`, and the SMTP username and
password. Since 4.0, Immich reads every setting from an `IMMICH_CONFIG_*`
environment variable too, such as `IMMICH_CONFIG_OAUTH_CLIENT_SECRET`, which a
`secretKeyRef` can fill. The script, the `runtime-config` volume, and the
`OAUTH_*` and `SMTP_*` variables add parts that can break.
