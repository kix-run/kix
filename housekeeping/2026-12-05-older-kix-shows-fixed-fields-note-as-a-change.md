# 2026-12-05 · `cli/kix-core/src/manifest/sent.rs` · An older Kix shows a new build-only annotation as a change to every object.

Kix 0.11.0 planned a cluster that this branch had deployed. Its package list showed `kix.run/fixed-fields` as removed from each Service, Deployment, and claim, and counted "3 changed in content", while it wrote none of them. Each Kix knows only its own list of annotations that are never sent (`GRAPH_NOTES`), so every annotation a later version adds shows up this way after a downgrade.
