+++
kind = "changed"
+++
Writing `packages.<name>`, `kix.contracts.<name>`, or `kix.modules.<name>` for a package, contract, or module that is experimental now fails with an error that gives the right spelling, such as "`packages.cert-manager` does not exist, because cert-manager is an experimental package. Write `packages.experimental.cert-manager`." Before, the error was `attribute 'cert-manager' missing`. `availablePackages = packages` still offers the stable packages only, and an experimental package named there without `experimental` is not offered. The error for a dependency that has no matching instance now names the Kix packages that answer it, and for an experimental one gives the line that adds it to `availablePackages`.
