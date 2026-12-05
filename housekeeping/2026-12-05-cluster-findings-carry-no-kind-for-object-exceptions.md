# 2026-12-05 · `kix/lib/scorecard.nix` · An entry of `scorecard.exceptions` with `object` or `instance` never matches a finding of a cluster-level rule.

A cluster rule's finding may set `namespace` and `resource`, and has no `kind` and no instance (`evaluateClusterRules`). `resolve` gets only its namespace as the target. An admin who wants to accept one finding of `architecture.noUntrackedReferences` for one object can target the namespace and nothing narrower. An accepting entry that names the object reports `scorecard.unusedAcceptance` and does not say why it matched nothing.
