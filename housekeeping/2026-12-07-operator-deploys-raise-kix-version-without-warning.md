# 2026-12-07 · `cli/kix-cli/src/commands/deploy/mod.rs` · `--operator` deploys and rollbacks never warn that they raise the Kix version.

With `--operator`, the in-cluster operator writes the deploy and names its own Kix version as the writer on the deploy lock. When that operator is a newer minor than the laptop or CI Kix that deployed last, older Kix is locked out of the cluster, and neither the CLI (`run_operator`) nor the operator says so. `kix::cluster::stops::raises` would need the operator's version, which the CLI does not compare here.
