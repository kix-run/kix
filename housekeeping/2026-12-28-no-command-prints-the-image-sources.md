# 2026-12-28 · `cli/kix-core/src/eval/build_files.rs` · No `kix` command prints `kix-image-sources.json`.

Every build writes the file, and
`docs/src/content/docs/reference/composition-helpers.mdx` § Image provenance
describes it for tools that update images. `BuildFiles` reads its path as
`image_sources`, and nothing uses that field.

With `builder = "kix"`, a tool can only reach the file by evaluating
`.#kixClusters.<name>.activationIndex` with its own Nix. For a cluster with a
Helm chart that stops with "Required system: 'kix-helm'", because the render
exists only in Kix's local store. It works after `kix bundle` or `kix build`
with `--store local?root=$XDG_CACHE_HOME/kix/store`, and the tool must then
read the file below that root. The page does not say so.

A fix could let `kix bundle` write the file beside the bundle, such as with
`--image-sources <file>`. One evaluation then gives both.
