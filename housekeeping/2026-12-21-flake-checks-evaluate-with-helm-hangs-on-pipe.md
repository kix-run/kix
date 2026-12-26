# 2026-12-21 · `cli/kix-cli/tests/commands_test.rs` · `flake_checks_evaluate_with_helm` can hang with its `nix eval` blocked writing to a pipe.

Run inside the `nixos/nix` container with a dirty work tree, the test sat for over an hour twice. Its child `nix eval --raw --show-trace .#checks.x86_64-linux` used no CPU and waited in `pipe_write`, so nothing was reading one of its output pipes. No other Nix process was using the store. The single-package form in the package-authoring skill (`evaluate level name` from `kix/package-eval.nix`) finished in minutes on the same tree.
