+++
kind = "added"
library = ["deps.<arg>.renamedFrom"]
+++
The `id` in a package's `deps.<arg>.renamedFrom` is now optional, so a package outside Kix can record a renamed dependency without a Kix change id. Without an id, an instance that still sets the old `deps` key fails with `[K3646]`, and the error for a missing dependency gives the earlier name with no id.
