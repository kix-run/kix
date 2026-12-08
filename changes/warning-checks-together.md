+++
kind = "fixed"
library = ["meta.name", "meta.warnings"]
+++
A package that sets `meta.warnings` to something other than an attribute set and does not set `meta.name` now gets both errors in one build. Before, Kix reported the missing `meta.name` only after the `meta.warnings` error was fixed.
