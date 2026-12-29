# 2026-12-29 · `cli/kix/src/cluster/secrets.rs` · A `username` key in the SOPS file of a database login replaces the name that `config.user` sets.

Kix writes `username` into the application's Secret from the package's `user`. When the SOPS file has a `username` too, the value from the file wins (`merge_string_data`). The server still creates `user`, so the application logs in with a name that the server does not know. The build passes. For five of the six packages `kix check` warns about a key that is not declared; for `cnpg-database` it does not, because both of its Secrets declare `username`.

`kix.loginSecrets` cannot see the keys of the file at build time. The deploy could refuse a key that is both in the file and written by the build with another value. The comment of `merge_string_data` documents that the file wins, and such a deploy succeeds today, so the refusal needs an `error` record.
