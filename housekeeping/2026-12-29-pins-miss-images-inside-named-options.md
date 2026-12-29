# 2026-12-29 · `kix/lib/eval/instance-pins.nix` · A pin file cannot hold an image that sits inside a named entry or a list.

`imageOptionPaths` reads only the image options at the top of a package. So the images of `keycloak`'s `themes.<name>`, `velero`'s `extraPlugins` and `cnpg-cluster`'s `extensions` can only be changed in Nix code, and `kix-image-sources.json` does not list them, so a tool that opens update pull requests cannot find them. `kix list images` and the SBOM do show them.

Named entries were tried on the branch `pins-inside-named-options`, which is not pushed: about 300 lines that read the module system's `valueMeta`. Build it when somebody runs a theme or a plugin from an image that should be updated by itself. A list would also need `extensions` to become a set by name, which breaks every cluster that sets it.
