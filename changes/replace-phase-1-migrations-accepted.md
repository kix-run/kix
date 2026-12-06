+++
kind = "note"
state = true
cli = ["kix deploy --operator", "kix rollback --operator"]
+++
No action is needed. When a plan includes replacements that delete stored data, `kix deploy --operator --accept-migrations` and `kix rollback --operator --accept-migrations` now list the affected objects in the `kix.run/accepted-replaces` annotation on the `Activation` record. During a deploy or rollback, the Kix operator stops before changing the cluster if a replacement would delete stored data for any object not in that list. When the deploy ends, whether it succeeds, fails, or deploys only part of the build, the operator removes the annotation. Any later `--operator` request on that record updates the list, or removes the annotation if the new request accepts no data-deleting replacements. During drift repair, including when restoring the current build after a failed deploy, the operator always refuses replacements that delete stored data, even for listed objects. Earlier versions of Kix ignore the annotation.
