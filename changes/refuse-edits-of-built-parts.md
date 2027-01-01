+++
kind = "error"
id = "K6061"
permanent = true
+++
The build now stops when a `partsOverlays` entry, or a package, sets a manifest field of a built object with `//`, such as `base.deployment // { spec = ...; }`. Kix never read such a field, so the change did not reach the cluster and nothing said so. Build the object again with its builder, starting from `base.<part>.rawManifest`, for example `scope.mkDeployment { inherit (base.deployment.rawManifest.metadata) name; spec = lib.recursiveUpdate base.deployment.rawManifest.spec { ... }; }`. Check the plan: the change takes effect with the next deploy.
