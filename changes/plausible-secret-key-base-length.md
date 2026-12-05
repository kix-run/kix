+++
kind = "error"
id = "K6552"
packages = ["experimental/plausible"]
+++
If a `plausible` instance uses a `secretKeyBase` key shorter than 64 bytes, generate a new key with `openssl rand -base64 48`, store it under `key` in the Secret for `deps.secretKeyBase`, and redeploy. Existing users must sign in again after the key changes. Previously, Plausible started with a shorter key and then failed with HTTP 500 on `/login` and every other page that sets a session cookie. The `migrate` init container now checks the key length before Plausible starts: if the key is under 64 bytes, the container exits with `[K6552]` in its log and the deploy fails. On existing `plausible` instances with a valid key, the first deploy after upgrading restarts each `plausible` pod once because the init container's command changes.
