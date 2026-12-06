+++
kind = "added"
library = ["kix.argValues"]
packages = ["experimental/prometheus-operator"]
+++
Existing clusters and packages need no changes. Package authors can now pass `boolean = true` to `kix.argValues` for boolean flags such as Go's `flag.Bool`: `--flag=value` returns `value`, bare `--flag` returns `"true"`, and Kix leaves the next argument alone. `prometheus-operator` now checks `--kubelet-endpointslice` in `extraArgs` with `boolean = true`. It accepts any Go boolean spelling whose final value is false, such as `-kubelet-endpointslice=0` or `--kubelet-endpointslice` followed by `--kubelet-endpointslice=false`, and still rejects the flag when enabled.
