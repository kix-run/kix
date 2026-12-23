# 2026-12-23 · `kix/packages` · Several packages write out the same refusal of a dependency that is not the package they need.

`kafka-cluster`, `kafka-topic`, `kafka-user`, and `envoy-gateway` each check that a
dependency publishes a field only one package has, such as `out.crds`, and call
`scope.fail` with the same sentences: the dependency is not a `<package>` instance,
for example because it uses `kix.mkImport`, and how to point it at one.

A library helper that takes the dependency, its argument name, the field, and the
package name would give every package the same message.
