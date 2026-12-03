# 2026-12-01 · `kix/lib/vocab/rbac.nix` · `mkRoleSet` and `mkClusterRoleSet` bind every role to one subject list, and neither makes a RoleBinding to a ClusterRole.

A field report (Kix 0.10.0) needed different subjects for each component, which takes one call per component, and a namespaced binding to a ClusterRole, which takes a hand-built `scope.mkResource`. The reference page `secrets-crds-and-rbac.mdx` shows both workarounds. Merging the calls with `//` drops parts on a name clash (see `2026-10-02-role-sets-merged-with-update-drop-parts.md`).
