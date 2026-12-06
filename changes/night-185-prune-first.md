+++
kind = "added"
cli = ["kix deploy --prune-first", "kix plan --prune-first"]
+++
`kix deploy --prune-first` deletes orphans before it applies anything. Use it on a full cluster, where new workloads cannot start until removed ones free CPU, memory, or ports: the removal and the addition then finish in one deploy. Each removed object stops before anything that replaces it starts, so a renamed Deployment or Service is unavailable until its new name is ready. `--prune-first` implies `--prune`. `kix plan --prune-first` lists the objects the deploy deletes first, and a saved plan records the flag as `flags.prune_first`. Without the flag, Kix still deletes orphans only after every apply, so the old object keeps serving until its replacement is ready.
