# 2026-12-05 · `cli/kix-cli/src/commands/deploy/mod.rs` · The end summary of a deploy does not count an object a failed replace deleted.

When Kubernetes refuses the new object after the delete, the failure line says the object was deleted and is not on the cluster. The `Cluster state:` lines below it still read `0 created and 2 configured object(s) are live on the cluster` and say nothing about the object that is gone.
