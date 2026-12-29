+++
kind = "error"
library = ["kix.mergeGuarded"]
id = "K6004"
permanent = true
+++
In custom packages that call `kix.mergeGuarded`, an entry of `locked` that is an attribute set may set only `path`, `use`, `reason` or `from` (never both), `fix`, and `id`. Any other attribute, such as a misspelled `use`, now stops the build with `[K6004]`. Before, Kix ignored it. Clusters that use only built-in packages need no changes.
