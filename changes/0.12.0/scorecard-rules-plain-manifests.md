+++
kind = "fixed"
library = ["scorecard.rules"]
+++
Custom `namespace` and `cluster` rules in `scorecard.rules` can now use manifest strings (such as `metadata.name` or `priorityClassName`) as attribute set keys. Previously, using a string derived from another resource's `out.name` as a key failed the build with `"is not allowed to refer to a store path"` because the string carried Kix dependency metadata. Kix now strips that metadata before passing manifests to `namespace` and `cluster` rules.
