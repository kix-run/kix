# 2026-12-29 · `cli/kix-cli/src/plan/migrations.rs` · With `--prune-first`, the plan says that a replaced stateful workload is deleted after the apply.

`--prune-first` deletes the objects that left the build before Kix applies
anything. The lines about a renamed stateful workload do not know the flag.
They say "will be deleted after the apply", or that `--prune` deletes it "after
the apply", in the text and in the Markdown of `kix plan`, `kix diff`, and
`kix deploy`. For a workload that holds data, the order matters: the old one is
gone before the new one starts.

The list of orphans gets this right (`cli/kix-cli/src/plan/mod.rs`, "to be
deleted before the apply (`--prune-first`)"). The lines in `migrations.rs` can
take the same flag.
