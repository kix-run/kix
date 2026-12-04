+++
kind = "fixed"
library = ["scope.mkCRD", "scope.mkCRDRef", "kix.mkImport"]
+++
Validation errors on `scope.mkCRD`, `scope.mkCRDRef`, and `kix.mkImport` `crds` entries now set the error record's `instance` field, so `kix check -o json` reports `instance` consistently with other build errors. This covers a missing `version`, an invalid `crdScope`, and malformed `readiness`, `crRequires`, `factBehavior`, or `controller` values.
