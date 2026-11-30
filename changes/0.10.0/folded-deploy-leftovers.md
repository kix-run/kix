+++
kind = "fixed"
+++
After a failed deploy or a `kix deploy --only` run, `kix plan` and `kix deploy` no longer treat resources from that unfinished build that were never applied to the cluster as orphans. Previously, Kix reported unapplied resources as orphans, tried to delete them under `--prune`, and recorded the unfinished build under `status.orphansKeptFrom` even when it wrote nothing to the cluster. Kix now counts a resource from an unfinished deploy as an orphan only when it exists on the cluster and that deploy's revision recorded applying it (or the live object carries this Kix cluster's `Apply` field-manager entry). `kix plan` also lists fields written by an unfinished deploy under `earlier_deploys`, naming that deployment record, instead of reporting them as drift.
