# 2026-12-15 · `kix/packages/experimental/infisical-operator` · The package has no builder for InfisicalDynamicSecretLease.

Operator 0.11.22 added the v1beta1 kind InfisicalDynamicSecretLease, and the
package vendors its CRD and RBAC but offers no `out.mkInfisicalDynamicSecretLease`.
A user who writes one through `kix.keep` or outside Kix must set `metadata` on
every target. Otherwise the operator copies the custom resource's labels and
annotations, Kix's identity annotation included, onto the Secret it writes
(`internal/util/kubetarget/metadata.go` upstream). Its targets have the same
`metadata` field as InfisicalStaticSecret targets, so `pinTargets` and
`withSecretRefs` in `default.nix` could likely build it the same way.
