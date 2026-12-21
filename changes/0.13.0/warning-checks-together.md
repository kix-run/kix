+++
kind = "fixed"
library = ["meta.name", "meta.warnings"]
+++
When a package sets `meta.warnings` to a value other than an attribute set (except `[]`) and omits `meta.name`, Kix now reports both errors in the same build. Previously, Kix reported the missing `meta.name` only after you fixed `meta.warnings`.
