+++
kind = "note"
state = true
cli = ["kix deploy --operator", "kix rollback --operator"]
+++
No action is needed. When a plan includes a stateful migration or a replacement that deletes stored data, `kix deploy --operator --accept-migrations` and `kix rollback --operator --accept-migrations` now set `kix.run/migrations-accepted: "true"` on the `Activation` record. Any later `--operator` request on that record removes the annotation unless the new plan also accepts migrations. During a deploy or rollback, the Kix operator stops before changing the cluster if a replacement would delete stored data and this annotation is absent. During drift repair, including when restoring the current build after a failed deploy, the operator always refuses replacements that delete stored data, even if the annotation is present. Earlier versions of Kix ignore the annotation.
