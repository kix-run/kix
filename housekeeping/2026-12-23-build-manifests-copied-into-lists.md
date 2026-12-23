# 2026-12-23 · `cli/kix-core/src/eval/store_graph.rs` · A plan holds each manifest of a build several times, because `StoreGraph` owns its manifests and most functions take `&[Value]`.

A plan of a cluster with 2,412 objects (5.4 MB of JSON) holds five parsed copies of about 31 MiB each at its peak of 261 MiB: the target build, the deployed build, a list of each one's manifests (`manifests_of` in `plan/planner.rs` and `plan/baseline.rs`), and the merged list for the prune (`Baseline::manifests`). When the target build is the deployed one, the two builds are the same files loaded twice. `kix diff` and `kix gc` build such lists too.

Decision required from Adam: whether `ResourceNode::manifest` becomes an `Arc<Value>` that the lists share, which removes three of the five copies and touches about 35 functions.
