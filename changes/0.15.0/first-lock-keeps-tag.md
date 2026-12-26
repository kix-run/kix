+++
kind = "fixed"
+++
`kix upgrade <input>` keeps the version that `flake.nix` names when it locks a new Kix input for the first time. Before, it changed that version to the one the input `kix` pins, and reported success. Pass `--to <version>` to choose another version.
