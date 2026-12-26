# 2026-12-23 · `cli/kix/src/cluster/graph.rs` · `kix graph` prints an object's whole subtree again under each object it depends on.

`ResourceGraph::to_tree` walks from each object without dependencies to everything that depends on it, and prints a shared subtree once for every path to it. For 2,412 objects the tree is 254 MB of text, and the command needs 304 MiB of memory to build it. `-o json` of the same graph needs 59 MiB. Nobody can read a tree of that size.

Decision required from Adam: whether the tree prints a shared subtree once and refers to it after that, as `cargo tree` does with `(*)`.
