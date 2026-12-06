+++
kind = "fixed"
+++
Commands that evaluate or build a project now report that no Kix project was found when neither the directory nor any parent directory contains `flake.nix`. This applies to both the current directory and local paths set with `--flake` or `KIX_FLAKE`. The error names the directory and shows how to point to your project directory with `--flake <DIR>` or `KIX_FLAKE`. Previously, Kix printed a raw evaluation error without mentioning `--flake` or `KIX_FLAKE`.
