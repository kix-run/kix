+++
kind = "fixed"
+++
Kix now checks keys read from a `Secret` or `ConfigMap` even when its `kix.run/cede-fields` annotation has a comma inside brackets or quotes, such as `[name="a",data=1]`. Previously, Kix split `kix.run/cede-fields` on every comma, so a selector key named `data`, `binaryData`, or `stringData` made Kix treat the object's data fields as ceded and skip missing-key validation.
