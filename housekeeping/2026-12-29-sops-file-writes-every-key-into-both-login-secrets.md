# 2026-12-29 · `cli/kix/src/cluster/secrets.rs` · A SOPS file with more keys than a login needs puts all of them into both Secrets of the login.

A database user created through `kix.loginSecrets` has a Secret beside the application and one beside the server, filled from the same SOPS file. The build declares `username` and `password`, or only `password`. The deploy writes every key of the file (`merge_string_data`). So a file that also holds an API key puts that key into the server's namespace, where nothing reads it. `kix check` warns about the keys that the build does not declare, and the deploy goes on. The docs say to keep only `password` in the file.

The deploy could write only the declared keys, as `kix.run/secret-keys` lists them. That needs a check first of which packages rely on a key they do not declare.
