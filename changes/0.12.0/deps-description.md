+++
kind = "added"
library = ["deps.<arg>.description"]
+++
Package authors can now document what a package expects from a dependency by setting `deps.<arg>.description`, such as required Secret keys or minimum key length. The package catalog displays this text in the Dependencies table on the package's page, and `plausible` now documents the 64-byte minimum for `secretKeyBase` there.
