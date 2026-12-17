+++
kind = "fixed"
+++
When `kix.checkPackageOptions` (or a package check from `kix.lib.mkFlake`) rejects a package's `options`, the error now links to https://kix.run/docs/reference/package-anatomy/#the-option-default-contract for the package option default rules. Previously, it pointed to `reference/package-schema/options`, a documentation page that does not exist.
