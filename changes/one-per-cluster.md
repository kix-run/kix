+++
kind = "error"
id = "K8891"
remove-in = "0.17"
library = ["meta.conflictsWith", "meta.onePerCluster"]
+++
In your own packages, replace `meta.conflictsWith` with `meta.onePerCluster`. If the package listed its own name, such as `conflictsWith = [ "cluster:my-operator" ];`, write `onePerCluster = "<why a cluster can run only one>";` and make sure that `meta.defaultAliases` names at least one alias. The build then refuses a second instance and prints your reason. A build with a package that still sets `meta.conflictsWith` stops with `[K8891]`. `onePerCluster` covers only instances of one package. No setting replaces an entry that names another package, or an entry without `cluster:`, which covered one namespace.

The packages of Kix that allow one instance per cluster now all say why when they refuse a second one.
