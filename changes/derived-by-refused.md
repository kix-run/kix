+++
kind = "error"
id = "K9375"
library = ["scope.mkResource", "scope.mkClusterResource"]
+++
Remove `kix.run/derived-by` from the `annotations` or `extra.metadata.annotations` of any resource a package builds. Kix now writes this annotation only on objects its own hooks build, and the scope builders reject it with `[K9375]`, so a package cannot mark its own network policy as derived to skip validation check 12.
