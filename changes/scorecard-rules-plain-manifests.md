+++
kind = "fixed"
library = ["scorecard.rules"]
+++
A namespace or cluster scorecard rule can now key an attribute set by a manifest field, such as `metadata.name` or `priorityClassName`. Before, a name that a package built from another resource's `out.name` stopped evaluation with "is not allowed to refer to a store path". These rules now receive manifests without Nix string context.
