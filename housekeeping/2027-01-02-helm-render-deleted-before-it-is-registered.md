# 2027-01-02 · `cli/kix-core/src/eval/helm.rs` · Two builds at the same time can leave the store with a chart render that is registered but missing.

Every later build that needs that render fails with "file '…-helm-render-….json' does not exist", also with `--no-cache`, until somebody runs `nix store delete` on the path. Two `kix build` of one cluster from two worktrees caused it on 2 January.

`register` puts the file in place and then runs `nix-store --load-db`. In between, the other build's Nix can try to build the same placeholder derivation. Nix finds an output that is not registered, deletes it, and only then reports the platform mismatch. `--load-db` then registers the path although the file is gone. The lock in `helm.rs` is Kix's own, and Nix does not know it. Each of the two steps was reproduced alone in a separate store with Nix 2.35.4.
