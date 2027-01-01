+++
kind = "changed"
packages = ["experimental/vcluster"]
+++
`vcluster` has the option `apiServer.extraArgs` for arguments to the virtual cluster's `kube-apiserver`, such as `--oidc-issuer-url`. It works with both stores. The same arguments under `settings.controlPlane.distro.k8s.apiServer.extraArgs` now fail the build: move them to `apiServer.extraArgs`.
