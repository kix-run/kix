+++
kind = "changed"
cli = ["kix plan", "kix deploy", "kix rollback", "kix diff"]
+++
No configuration changes are needed. If a script matches replacement messages in `kix plan`, `kix diff`, `kix deploy`, or `kix rollback`, update it to match `because <fields> cannot change in place` instead of `because Kubernetes cannot change <fields> in place` (full line: `<object> will be deleted and recreated because <fields> cannot change in place.`). Kix dropped `Kubernetes` from the message because replacement now covers custom resources with `replaceOnChange` as well as built-in Kubernetes kinds.
