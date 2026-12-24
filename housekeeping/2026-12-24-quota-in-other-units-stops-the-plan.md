# 2026-12-24 · `cli/kix/src/plan` · A namespace quota rewritten in other units stops `kix plan` with a package index error.

Changing `limits.memory` of a namespace's quota from `1Gi` to `1024Mi`, and
nothing else in the ResourceQuota, fails with "build package index
(`kix-packages.json`) and manifest objects disagree", which names the
ResourceQuota under "writes not shown". The message blames another Kix version
or an edited build, and building again does not help. The differ treats equal
quantities as no change (`same_quantity` in
`cli/kix-core/src/manifest/diff/equivalence.rs`), so the plan shows no write,
while the object's identity hash changed, so the deploy would write it. An
object of an instance may do the same.
