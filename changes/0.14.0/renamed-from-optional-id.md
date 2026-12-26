+++
kind = "added"
library = ["deps.<arg>.renamedFrom"]
+++
`deps.<arg>.renamedFrom` now accepts a rename without `id`, so a package outside Kix can mark a renamed dependency, for example `deps.cache.renamedFrom = { name = "redis"; };`. A cluster that still sets `deps.redis` on an instance of that package then fails with `[K3646]` and is told to use `deps.cache` instead.
