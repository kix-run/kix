+++
kind = "silent"
packages = ["experimental/immich"]
+++
Settings that an administrator saved in Immich's admin UI can take effect again when you upgrade `immich` to Immich 4.0.1. Immich 3.4.3 ignored all of them while the `settings` option, an `oidc` dependency, or an `smtp` dependency was in use. Immich 4.0.1 ignores only the ones that these set, and the admin UI shows only those as read-only. If you use any of the three, run `SELECT value FROM system_metadata WHERE key = 'system-config';` in the Immich database before you upgrade. For each saved value you do not want, set the value you want in `settings`. Machine learning now also follows the `machineLearning` dependency alone. If you changed the machine learning URLs in the admin UI, or turned machine learning on there without that dependency, Immich 4.0.1 ignores that change. To use a worker outside the namespace, add a `kix.mkImport` with the alias `machineLearning` whose `out` sets `fqdn` and `port`.
