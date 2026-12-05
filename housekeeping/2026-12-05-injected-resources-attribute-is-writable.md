# 2026-12-05 · `kix/lib/eval/instance.nix` · A package can add to an instance's hook resources by writing `_injectedResources` on a workload.

`_scopeInjectedResources` reads `_injectedResources` from every part, and nothing checks that a workload interceptor set it. A package that writes `mkDeployment { ... } // { _injectedResources = [ policy ]; }` puts its own resource in `_hookResources`. Check 12 skips a network policy found there (`hookBuiltPaths` in `kix/lib/eval/cluster.nix`), and the resource also escapes the package's warning names.

No fix can make the attribute impossible to set from Nix. Every value a package returns is an attribute set it can change with `//`, and the library has no state in which to keep its own copy of what a workload interceptor emitted. The interceptor policies do need the check 12 skip: the netpol interceptor emits policies into a dependency's namespace whose selector comes from a ServiceRef or an operator's pods, which have no pod template in the build.

Decision required from Adam: how far to close this.

- A. Mark what hooks build in the manifest. `emit` seals with an annotation such as `kix.run/derived-by: netpol`, the package builders refuse that key, and check 12 reads the manifest instead of `_hookResources`. A package can then forge it only by building a resource without the builders (`builtins.toFile`). Cost: every derived policy and every PodDisruptionBudget gets a new annotation, and every workload whose `kix.run/depends-on` names a derived policy changes too, so the first deploy after the upgrade applies most objects again (no pod restarts, because the pod templates do not change). It needs a `note` record with `state = true`. A reader of the manifests also sees which objects Kix derived.
- B. Run the interceptors again where the instance drains them, from the arguments `sealWorkload` stored on the workload. Cost: the network policy derivation runs twice per workload, and a package can still forge the stored arguments, which then gives a policy Kix derived for a workload that does not exist.
- C. Leave the channel and catch the shortcut in review: a package-review checklist item and a lib test that fails when a package under `kix/packages/` names an `_`-prefixed library attribute. Cost: it guards this repository's packages only.

Recommendation: A, in the next minor release with other changes that re-apply objects, because it makes check 12 read the artifact itself and costs one re-apply. C is the cheap stopgap until then.
