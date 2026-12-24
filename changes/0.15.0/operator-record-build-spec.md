+++
kind = "fixed"
cli = ["kix deploy --operator", "kix rollback --operator"]
state = true
+++
`kix deploy --operator` and `kix rollback --operator` write the build's `spec.instances`, `spec.consumers`, and `spec.interfaces` to the `Activation` record, as a deploy without `--operator` does. Before, the record left them out, so `kix status` wrongly warned that a platform deployed through the operator no longer published a consumer's interface. For a record that an older Kix wrote, `kix status` now says that it cannot compare the two.
