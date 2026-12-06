+++
kind = "fixed"
library = ["scope.mkCRD", "scope.mkCRDRef", "kix.mkImport"]
+++
Errors from `scope.mkCRD`, `scope.mkCRDRef`, and `kix.mkImport` `crds` declarations now report `instance` in terminal output and `kix check -o json` (and `package` for built-in packages). This covers invalid `version`, `servedVersions`, `crdScope`, `readiness`, `crRequires`, `factBehavior`, and `controller` values.
