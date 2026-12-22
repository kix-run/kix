+++
kind = "error"
packages = ["cnpg-cluster"]
id = "K6279"
remove-in = "0.14"
removed = true
+++
On `cnpg-cluster` instances that set `extensions`, replace `version` on each entry with `provides`, mapping each extension name passed to `CREATE EXTENSION` to its version (for example, replace `version = "0.8.5";` with `provides = { vector = "0.8.5"; };`). Kix now stops the build with `[K6279]` when an `extensions` entry sets `version`. With `provides`, one container image can supply multiple extensions, or `{ }` when an image supplies only shared libraries. Each entry's `name` now names only the image volume mounted at `/extensions/<name>`, so it no longer needs to match the extension name.
