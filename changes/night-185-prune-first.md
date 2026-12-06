+++
kind = "added"
cli = ["kix deploy --prune-first", "kix plan --prune-first"]
+++
No action is needed. `kix deploy` and `kix plan` now accept `--prune-first` (which implies `--prune`) to delete removed resources before applying any changes. Use it on a full cluster when new workloads cannot start until removed ones free CPU, memory, or ports. Because removed resources stop before Kix applies anything else, a renamed Deployment or Service is unavailable until its replacement is ready. With `--prune` alone, Kix still deletes removed resources after all changes are applied, so old workloads keep serving until their replacements are ready. `kix plan --prune-first` lists the resources that will be deleted first, and saved plans record the flag as `flags.prune_first`.
