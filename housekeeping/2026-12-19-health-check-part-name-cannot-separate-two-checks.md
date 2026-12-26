# 2026-12-19 · `kix/lib/vocab/health-check.nix` · `kix.healthCheck` takes `partName`, but a second call still builds objects with the same names.

Each call names its ConfigMap `<instance>-health-script` and its Job `<instance>-health`, whatever `partName` is. So a package that calls `kix.healthCheck` twice and sets `partName` on one call avoids the part collision and then builds two objects of the same kind and name. The duplicate-part error in `kix/lib/eval/helpers.nix` (`duplicatePartsError`) does not suggest `partName` for health checks for this reason.
