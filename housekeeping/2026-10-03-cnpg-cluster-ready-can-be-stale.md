# 2026-10-03 · `kix/packages/cnpg-operator` · A CNPG Cluster can report Ready from the previous spec right after a change.

Kix's declared readiness waits for `observedGeneration` to catch up, and
reads it from the condition itself when the condition carries one
(`observed_generation` in `cli/kix/src/cluster/readiness/declared.rs`).
CloudNativePG 1.30.2, the version `cnpg-operator` pins, writes no
`observedGeneration` on the Cluster's `Ready` condition or in its status.
After a spec change, `kix deploy` can treat a Cluster as ready before the
operator has reconciled it, so consumers roll against the old state.

Seen on 2026-12-06 on kind, with a concrete cost. Changing an extension
image in `cnpg-cluster`'s `extensions` (pgvector 0.8.4 to 0.8.5) made the
deploy read the Cluster as ready at once. The Database then went in, and
`ALTER EXTENSION vector UPDATE TO '0.8.5'` failed until the instance pod
restarted on the new image about three minutes later. Kix's 180-second idle
budget ran out first, so the deploy failed and skipped the Database's
consumers. The operator finished the update by itself, and a second
`kix deploy` completed. The docs and the `extensions` option tell users to
run the deploy again.

Upstream has fixed the cause. cloudnative-pg#11560 (merged 2026-11-30 into
`main` and `release-1.30`, in `v1.31.0-rc2`, not in any stable release yet)
sets `observedGeneration` on the `Ready` condition to the generation the
reconcile loop evaluated. The loop registers the healthy phase, and with it
`Ready=True`, as its last step, after any rolling update is done
(`internal/controller/plugins.go`, `RegisterPhase` in
`internal/controller/cluster_status.go`). So `Ready=True` at the current
generation proves the operator has rolled the pods for that spec. Kix
already reads that field, so no Kix code needs to change.

No signal in 1.30.2 proves the same thing. `status.phase` is also left
over from the previous spec right after a change, and nothing in the status
carries a generation or a spec hash.

Decided (option A, 2026-12-06): wait for the first stable CloudNativePG
release with #11560, which will be 1.30.3 or 1.31.0. Pinning `v1.31.0-rc2`
and having Kix compare pods with the spec were rejected. When that release
ships:

1. Bump `cnpg-operator` to it (the crd-vendoring skill covers the CRDs).
2. On kind, deploy `clusters/test-cnpg.nix` with the pgvector 0.8.4
   extension image (`ghcr.io/cloudnative-pg/pgvector:0.8.4-18-trixie`,
   digest
   `sha256:8d83dfecf41452a7638f3234d9877402bf3f750a5db39d4b9c9700bbec8702ac`,
   `version = "0.8.4"`), then switch to the 0.8.5 image the file pins and
   deploy again. Confirm that this one deploy finishes with Metabase ready
   and `vector` at 0.8.5 in the app database.
3. Delete the "run `kix deploy` again" text from the `extensions` option
   description in `kix/packages/stable/cnpg-cluster/options.nix`, from the
   header comment in `kix/packages/stable/cnpg-cluster/default.nix`, and
   from "Upgrading a CloudNativePG extension image" in
   `docs/src/content/docs/reference/dependency-contracts.mdx`. If
   `changes/cnpg-extension-images.md` is still unreleased, delete it there
   too. If it has been released, say in the bump's change record that one
   deploy now finishes.
4. Delete this entry.
