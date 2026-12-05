+++
kind = "note"
state = true
cli = ["kix deploy --operator", "kix rollback --operator"]
+++
No action is needed. When a plan includes a replacement that deletes stored data, `kix deploy --operator --accept-migrations` and `kix rollback --operator --accept-migrations` now list the objects of those replacements in the `kix.run/accepted-replaces` annotation on the `Activation` record. Any later `--operator` request on that record that accepts no such replacement removes the annotation, and the operator removes it when the deploy finishes. During a deploy or rollback, the Kix operator stops before changing the cluster if a replacement would delete the stored data of an object the annotation does not list. During drift repair, including when restoring the current build after a failed deploy, the operator always refuses replacements that delete stored data, even if the annotation lists the object. Earlier versions of Kix ignore the annotation.
