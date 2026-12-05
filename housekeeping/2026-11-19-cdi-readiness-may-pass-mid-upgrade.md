# 2026-11-19 · `kix/packages/experimental/cdi` · A CDI version change reports "Deploy complete" while cdi-operator is still upgrading CDI.

Checked on kind on 2026-12-05 with `test-virtualization`, from v1.66.1 to v1.67.0. The deploy changed the operator's Deployment and printed "Deploy complete" at about 23:09:34. It never waited on the CDI resource, because the resource's spec does not name a version, so the deploy left it unchanged. At 23:09:31 the resource still read phase `Deployed` at `v1.66.1`. Just after the deploy it read `Upgrading`, with `targetVersion` `v1.67.0`, and it reached `Deployed` at `v1.67.0` at 23:09:57.

So cdi-operator does leave `Deployed` during an upgrade, but only once the new operator runs. A readiness rule on `/status/phase` alone would pass on the old `Deployed` too. The kubevirt package waits for `status.observedKubeVirtVersion`. CDI has `status.observedVersion`, and the deploy would also have to wait on the CDI resource when only the operator changed.
