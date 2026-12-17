# 2026-12-15 · `kix/lib/meta.nix` · A package cannot make `meta.unsafe` or `meta.podSecurity` depend on one of its options.

Kix reads `meta` once per package with an empty scope (`meta.peekPackageMeta`), so a grant or a Pod Security level that only some values of an option need must be declared for every instance or for none. The `vcluster` package therefore dropped its `podSecurity = "privileged"` value instead of requiring the `privileged` grant for it, and labels every instance's namespace `baseline`, even when the instance enforces `restricted` inside.
