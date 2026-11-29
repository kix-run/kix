# Cluster modules get a hand-picked `kix`, which the stock modules cannot run on

A cluster module receives a default `kix` that `kix/lib/eval/cluster.nix` builds by hand: `mkImport`, `interface`, and the version value and helpers. The public `kix` has far more. The stock modules in `kix/modules/experimental/` (for example `monitoring.nix` and `irsa-webhook.nix`) read `kix.flavors`, `kix.types`, `kix.modules` and `kix.cloudIdentity`, so they only work when the cluster passes `specialArgs = { inherit kix packages; }`.

So there are three different `kix` values: the public one, the package one, and the module default. Each new helper has to be added to the module list by hand.

Options:
1. Give cluster modules the public `kix` by default. This is the cleanest, but it needs a check that nothing in the public set clashes with module evaluation.
2. Keep the short list and document it as the module contract.

Recommendation: option 1, in a minor release.
