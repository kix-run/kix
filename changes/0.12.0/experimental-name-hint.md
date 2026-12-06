+++
kind = "changed"
+++
No configuration changes are needed. When a package, contract, or module is only experimental, `packages.<name>`, `kix.contracts.<name>`, and `kix.modules.<name>` now fail with an error showing the `experimental` name (such as `packages.experimental.cert-manager`) instead of `attribute '<name>' missing`. `availablePackages = packages` still includes only stable packages, and `availablePackages` skips `packages.<name>` entries for experimental packages. When a required dependency has no matching instance, the error now lists the built-in packages that provide it and shows how to add an experimental package to `availablePackages`.
