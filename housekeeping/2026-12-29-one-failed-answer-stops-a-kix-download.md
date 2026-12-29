# 2026-12-29 · `cli/kix/src/release/download.rs` · Kix gives up on a download at the first 5xx answer.

On 29 December, kix.run answered one request for `/releases/index.json` with 500, and `kix upgrade --to` stopped with "could not download https://kix.run/releases/index.json: the server answered 500 Internal Server Error". Fifteen requests a minute later all worked. `fetch` asks once, so any command that needs the index or an archive fails the same way, in CI too. Nothing in the message says that running the command again may help.
