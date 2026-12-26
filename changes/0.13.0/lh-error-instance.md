+++
kind = "fixed"
+++
Build errors from `scope` resource builders, pod reference and resource checks, and `kix.expose` now report the failing instance (and its package, for built-in packages). In `kix check -o json`, these errors now set `instance` and `package`, and `message` no longer begins with the instance name. Previously, resource builders omitted `package`, `kix.expose` and pod checks embedded the instance name in `message`, and errors on resources built with `scope.forNamespace` reported the target namespace instead of the instance's own namespace.
