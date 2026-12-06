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

Decision required from Adam:

- **A. Bump `cnpg-operator` to the first stable release with #11560
  (1.30.3 or 1.31.0), and nothing else.** Cost: none in Kix code. Until
  that release, users of `cnpg-cluster` `extensions` run `kix deploy` twice
  after an extension image change, as the docs say, and any Cluster spec
  change can let consumers start early. Recommended.
- **B. Pin `v1.31.0-rc2` now.** Fixes it today. Cost: a release candidate
  in a stable package, a new minor's CRDs and behaviour before upstream
  calls them stable, and a second bump when 1.31.0 ships.
- **C. Have Kix compare each instance pod with the Cluster spec.** Works on
  1.30.2. Cost: Kix reimplements CloudNativePG's rollout decision (which
  pod fields count, image volumes, rollout delays), and gets it wrong when
  upstream changes it. Not recommended.

Once the bump lands, rerun the 0.8.4 to 0.8.5 test on kind (it should
finish in one deploy), drop the "deploy again" text from the
`cnpg-cluster` `extensions` option and the dependency contracts page, and
delete this entry.
