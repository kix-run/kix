+++
kind = "fixed"
+++
Validation of `Secret` and `ConfigMap` key references no longer splits `kix.run/cede-fields` paths on commas inside bracketed list selectors or quoted values, such as `[name="a",data=1]`. Previously, a selector key named `data`, `binaryData`, or `stringData` caused Kix to treat the `Secret` or `ConfigMap` as ceding its data fields and skip checking keys read from it.
