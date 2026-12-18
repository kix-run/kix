+++
kind = "added"
library = ["deps.<arg>.renamedFrom"]
+++
A package outside Kix can now rename a dependency with `deps.<arg>.renamedFrom` and leave out `id`. Kix change IDs belong to Kix, so such a package has none to give. An instance that still sets the old `deps` key then fails with `[K3646]` and gives the new name. When no instance provides `<arg>`, the error gives the old name and no change ID. No configuration changes are needed.
