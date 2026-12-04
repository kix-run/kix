+++
kind = "fixed"
library = ["scope.mkCRDRef", "kix.mkImport"]
+++
Errors about a `scope.mkCRDRef` declaration or a `crds` entry of `kix.mkImport`, such as a missing `version`, now name the instance in the error's `instance` field, as other build errors do, instead of in the message text. `kix check -o json` reports the instance for them.
