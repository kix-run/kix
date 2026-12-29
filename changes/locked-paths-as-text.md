+++
kind = "added"
library = ["kix.mergeGuarded"]
+++
`kix.mergeGuarded` reads a path in `locked` as text, such as `"spec.replicas"`. A list of names still works, and a name with a dot in it needs one. An entry can also set `reason` or `from`, `fix`, and `id`, as in `kix.mergeEnv`, and the error then says why the package keeps the path.
