# 2026-12-16 · `kix/lib/surface.nix`, `docs/src/content/docs/reference/` · Nothing checks the reference pages against the list of `kix` names.

`surface.nix` lists every name in the three `kix` sets and who sees each one. Only the library reads it. The reference pages (`composition-helpers.mdx`, `package-anatomy.mdx`, and others) list helpers by hand, so a new helper, a removed one, or a name that moves between packages and clusters goes undocumented until someone notices. A docs check could read the list from `surface.nix`.
