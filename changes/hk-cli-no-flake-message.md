+++
kind = "fixed"
+++
Kix now says it found no project, and names `--flake`, when it runs in a folder with no `flake.nix` in it or in any folder above it. Before, it printed Nix's own error under the full `nix eval` command line.
