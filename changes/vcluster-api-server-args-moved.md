+++
kind = "error"
id = "K6311"
permanent = true
packages = ["experimental/vcluster"]
+++
If you set `settings.controlPlane.distro.k8s.apiServer.extraArgs` on a `vcluster` instance, move its list to the new option `apiServer.extraArgs`. The package now writes that setting itself, and the build stops with `[K6311]` while your definition sets it. The arguments reach the API server unchanged.
