# 2026-12-23 · `kix/lib/eval/resolve.nix` · A cluster cannot say that it does not want an optional dependency.

When the only match for an optional build argument is in another namespace,
`kix check` warns with `library.optionalDependencyInOtherNamespace` and gives
the `ref` line to add. A user who does not want the dependency has no line to
write: `deps.<arg> = null` means the same as leaving it out, so the warning
stays for good. In the same way, nothing keeps an instance from binding a
match in its own namespace. The resolver reads `deps.<arg>` after its default
of null is applied, so it cannot tell the two apart today.

The error messages of packages suffer too. `kix.expose` answers a Gateway and
an ingress-nginx that both bind with "Wire exactly one via deps", which does
not help when the other one binds by its alias. The only way out is
`aliases = [ ]` on the provider, which takes it away from every other
instance as well.
