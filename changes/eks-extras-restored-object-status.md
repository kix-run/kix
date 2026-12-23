+++
kind = "fixed"
cli = ["kix status"]
+++
`kix status` no longer reports an object as missing when it is on the cluster but a restore from a backup created it again without Kix's field ownership, such as a `Namespace` that Velero restored. It now shows `not checked for changes` until the next `kix deploy` applies the object.
