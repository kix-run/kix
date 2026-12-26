+++
kind = "error"
library = ["kix.mergeEnv"]
id = "K1058"
permanent = true
+++
In custom packages that call `kix.mergeEnv`, update each `owned` entry so it is an attribute set that sets either `from` or `reason` (never both) and only the optional attributes `vars`, `names`, `fix`, and `id`. Clusters that use only built-in packages need no changes. `kix.mergeEnv` now validates every `owned` entry and stops the build with `[K1058]` if an entry is invalid. Previously, Kix did not check `owned` entries, so a typo such as `name` instead of `names` left those variables unreserved without reporting an error. An `owned` entry can also now set `id` to a change ID (such as `"K0001"`) to prefix errors for its reserved variables with `[<id>]`, matching `kix.mergeArgs`.
