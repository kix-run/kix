+++
kind = "fixed"
library = ["scope.mkCRDRef", "kix.mkImport"]
+++
Validation errors on `scope.mkCRDRef` and `kix.mkImport` `crds` entries (such as a missing `version` or invalid `crdScope`) now set the error record's `instance` field instead of embedding `<namespace>/<instance>` inside the message string, so `kix check -o json` reports `instance` consistently with other build errors.
