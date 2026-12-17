+++
kind = "error"
id = "K6552"
packages = ["experimental/plausible"]
permanent = true
+++
Make sure `key` in each `plausible` instance's `secretKeyBase` Secret (`deps.secretKeyBase`) is at least 64 bytes. If it is shorter, generate a new key with `openssl rand -base64 48`, store it under `key` in that Secret, and deploy. Changing the key signs out existing users. The `migrate` init container now checks this key before Plausible starts. If it is shorter than 64 bytes, `migrate` logs `[K6552]` and exits, and the deploy fails. Previously, Plausible started with keys of 32 to 63 bytes, then returned HTTP 500 on `/login` and every other page that sets a session cookie. Because the Deployment stops its old pod before starting the new one, deploying with a short key leaves Plausible down and drops incoming events until you replace the key. Instances with a key of 64 bytes or more need no changes. The first deploy after upgrading restarts each `plausible` pod once because the `migrate` init container's command changed.
