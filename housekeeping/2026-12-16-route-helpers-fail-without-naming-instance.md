# 2026-12-16 · `kix/lib/vocab/expose.nix` · `kix.ingress.fromService` and `kix.httpRoute.fromService`/`fromPaths` raise errors that name no instance.

These helpers, and the `resolveServicePort` calls inside them, use `core/error.nix`'s `fail` instead of the scope's. Their errors, such as a bad `pathType` or a port the Service does not expose, carry no `instance` or `package` field. In a cluster with several instances of one package, the user must guess which one failed. `kix.withMounts` gets the instance's own `fail` from `packageInputs` in `eval/instance.nix`, which these could follow.
