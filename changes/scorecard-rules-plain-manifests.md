+++
kind = "fixed"
library = ["scorecard.rules"]
+++
Custom `namespace` and `cluster` rules in `scorecard.rules` can now use manifest strings (such as `metadata.name` or `priorityClassName`) as attribute set keys. Previously, indexing an attribute set by a string built from another resource's `out.name` failed evaluation with `"is not allowed to refer to a store path"`, because those strings carried Kix dependency metadata; Kix now strips that metadata before passing manifests to `namespace` and `cluster` rules.
