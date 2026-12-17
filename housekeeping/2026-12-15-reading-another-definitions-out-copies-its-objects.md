# 2026-12-15 · `kix/lib/eval/cluster.nix` · A cluster definition that reads another definition's instance `out` silently builds that instance's objects too.

`buildCluster` returns `instances`, so a definition can `import` another and read, say, `host.instances.hello.web.out.name`. The string carries the other build's resources as dependencies, so the Deployment, ConfigMap, Service, and Namespace of `hello/web` land in the reading cluster's build and would be deployed there. No warning names the import. Found with a probe cluster that copied `example-hello`'s `web` into its own build.
