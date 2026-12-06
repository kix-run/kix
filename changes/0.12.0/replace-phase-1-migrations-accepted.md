+++
kind = "note"
state = true
cli = ["kix deploy --operator", "kix rollback --operator"]
+++
No action is needed. When a plan replaces objects and deletes their stored data, `kix deploy --operator --accept-migrations` and `kix rollback --operator --accept-migrations` now record those objects in the `kix.run/accepted-replaces` annotation on the `Activation` record. During a deploy or rollback, the Kix operator stops before changing the cluster if replacing an unlisted object would delete stored data. Kix removes the annotation when a deploy finishes or marks the record `Failed` or `Partial`. Any new `--operator` request on that record updates the list, or removes the annotation when no data-deleting replacements are accepted. During drift repair, including when restoring the current build after a failed deploy, the operator always refuses data-deleting replacements. Earlier versions of Kix ignore the annotation.
