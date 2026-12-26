+++
kind = "fixed"
+++
`kix deploy` and `kix status` now count a Deployment, StatefulSet, or DaemonSet as ready only when Kubernetes counts its pods as available. A workload that sets `spec.minReadySeconds` is ready only after its pods have stayed ready that long, so a pod that crashes in that time no longer counts as ready. The wait for each such workload can take up to `minReadySeconds` longer. For them, `--timeout` does not run while ready pods wait out `minReadySeconds`, and the 5-minute limit per object grows by `minReadySeconds`. A pod with no readiness or startup probe and no `minReadySeconds` still counts as ready as soon as its containers start.
