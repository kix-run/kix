# 2026-12-05 · `cli/kix/src/cluster/inventory.rs` · `read_candidates` looks up each prune candidate's API by kind alone, so a kind two groups serve can be read from the wrong group.

`read_candidates` builds a map from kind to API and ignores the candidate's group. A cluster that serves `Job` in `batch` and in `batch.volcano.sh` maps both to whichever group discovery listed last, so the GET for a candidate of one group goes to the other, and the candidate reads as gone or as the wrong object. `discovery::find` exists to look an API up by group and kind, and its comment warns about this case.
