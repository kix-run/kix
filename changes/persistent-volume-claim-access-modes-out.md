+++
kind = "added"
packages = ["persistent-volume-claim"]
+++
The `persistent-volume-claim` package now gives its access modes as `out.accessModes`, separated by spaces, so a package that takes the claim as `storage` can tell whether pods on several nodes can mount it.
