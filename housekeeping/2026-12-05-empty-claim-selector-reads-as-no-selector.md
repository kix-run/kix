# 2026-12-05 · `kix/lib/core/kind-facts.nix` · A claim's `spec.selector: {}` is recorded as no selector, and Kubernetes tells the two apart.

`clean` drops an empty set before a fixed field is hashed. On a PersistentVolumeClaim, `spec.selector: {}` is not the same as no selector to Kubernetes, and changing one to the other is refused. Kix plans no replace for it, so the dry run of the in-place apply reports the immutable-field refusal.
