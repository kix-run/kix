# 2026-11-24 · `cli/kix-cli/src/commands/export.rs` · `kix export` includes the `kube-system` Namespace in plain YAML meant for another tool.

By default, `kix export` on a `kind`-flavored cluster writes `_cluster/Namespace-kube-system.yaml`. When Flux applies that export and its `Kustomization` is later removed with pruning enabled, Flux tries to delete `kube-system`, which the API server refuses, and the `Kustomization` stays stuck until someone suspends it. `move-from-flux-to-kix-in-phases.mdx` tells the reader to delete the file by hand, and `export-plain-yaml.mdx` does not mention it.

The Namespace object carries what the cluster sets on it: the labels and annotations from `namespaces.<name>`, the Pod Security level (`kix/lib/eval/namespace.nix`), and a platform interface's consumer label (`kix/lib/eval/cluster.nix`, `namespaceConfig`). Options:
- (a) Skip the Namespace objects Kubernetes creates itself (`default`, `kube-node-lease`, `kube-public`, `kube-system`) and print exactly which labels, annotations, and Pod Security level the export leaves out. Cost: the receiving tool never applies those settings, and a tool that already applied the file would now try to prune it.
- (b) Add a dedicated flag that chooses whether the export writes those Namespace objects. Cost: one more flag to document and test, and the default still has to be chosen.
- (c) Keep the manual step in `move-from-flux-to-kix-in-phases.mdx` and say the same in `export-plain-yaml.mdx`. Cost: every reader must remember to delete the file, and an export with `--force` writes it again.
