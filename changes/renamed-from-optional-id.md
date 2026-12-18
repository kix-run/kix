+++
kind = "added"
library = ["deps.<arg>.renamedFrom"]
+++
No configuration changes are needed. Custom packages can now omit `id` in `deps.<arg>.renamedFrom` when renaming a dependency. When `id` is unset, setting the old `deps` key on an instance fails with `[K3646]` and names `<arg>`, and a missing `<arg>` dependency reports the previous name without a change ID.
