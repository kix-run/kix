# 2026-12-29 · `kix/lib/eval/instance-pins.nix` · A pin file cannot hold an image that sits inside a named or listed option.

`imageOptionPaths` reads only the image options at the top of a package, and does not go into `attrsOf` or `listOf`. So the images of `cnpg-cluster`'s `extensions` and of `keycloak`'s `themes.<name>.image` can only be changed in Nix code, and `kix-image-sources.json` does not list them, so a tool that opens update pull requests cannot find them. `kix list images` and the SBOM do show them.
