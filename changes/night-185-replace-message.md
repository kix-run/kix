+++
kind = "changed"
cli = ["kix plan", "kix deploy", "kix rollback", "kix diff"]
+++
No configuration changes are needed. If a script matches the replacement text in `kix plan`, `kix diff`, `kix deploy`, or `kix rollback`, update it for the new wording: Kix now prints `<object> will be deleted and recreated because <fields> cannot change in place.` instead of `<object> will be deleted and recreated because Kubernetes cannot change <fields> in place.` Replacement now covers custom resources whose operator or admission webhook rejects in-place updates, as well as built-in Kubernetes fields.
