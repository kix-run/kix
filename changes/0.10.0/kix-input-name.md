+++
kind = "error"
id = "K9179"
remove-in = "0.14"
removed = true
+++
Kix reads the Kix library only from the flake input named `kix`. A project whose input is named `kixpkgs` stops with `[K9179]`. Rename the input to `kix` in `flake.nix`, including `inputs.kixpkgs.lib.mkFlake` and any `inputs.kixpkgs.inputs.nixpkgs.follows` line, then run `kix upgrade --to <version>` with the version the project uses now to lock it, and `kix upgrade` to move to a newer version.
