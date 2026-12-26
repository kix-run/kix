+++
kind = "added"
packages = ["valkey"]
+++
One `valkey` can serve applications in other namespaces. Name it on the application, as in `deps.redis = ref.cache.valkey`, and give the application a secret of its own with the same password. Kix writes the network policies on both sides. Until now the build refused such a `ref`.
