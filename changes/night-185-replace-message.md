+++
kind = "changed"
cli = ["kix plan", "kix deploy", "kix rollback", "kix diff"]
+++
In `kix plan`, `kix diff`, `kix deploy`, and `kix rollback`, the message for a replaced object now reads `<object> will be deleted and recreated because <fields> cannot change in place.` instead of `...because Kubernetes cannot change <fields> in place.`, since custom resources can also require replacement when their operator or admission webhook rejects in-place updates.
