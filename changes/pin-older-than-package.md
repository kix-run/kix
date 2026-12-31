+++
kind = "error"
library = ["kix.pins"]
id = "K9604"
permanent = true
+++
Kix no longer builds an instance whose pin in the pin file is older than the version the package uses, unless the pin says why. The error names each such pin and both ways out. To use the package's version, remove the pin with `kix pin rm <namespace>/<instance>`. To stay on the older version, run `kix pin set <namespace>/<instance> --hold-back "<reason>"`. Kix compares the versions only when the pin and the package name the same repository.
