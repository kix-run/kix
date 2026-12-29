# 2026-12-29 · `kix/lib/eval/validate.nix` · Two objects of the same kind and name in different API groups count as one duplicate.

`resourceId` joins kind, namespace, and name, and leaves the API group out. So a `Cluster` of CloudNativePG and a `Cluster` of another operator with the same name in one namespace stop the build with "Duplicate resource", although Kubernetes accepts both. The user has to rename one. The id is also the key of other checks in the file, which look objects up by it, so adding the group touches them too.
