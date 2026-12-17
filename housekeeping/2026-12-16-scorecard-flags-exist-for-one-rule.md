# 2026-12-16 · `kix/lib/scorecard.nix`, `kix/lib/modules.nix` · The custom-rule fields `acceptable` and `scorecard.ruleDefaults` exist for one rule or one case.

Only the reserved rule `scorecard.unusedAcceptance` sets `acceptable` and `acceptableByCluster`. `scorecard.ruleDefaults.severity` matters only for a custom rule that omits `severity`, and `rules/registry.nix` ignores it (`rule.severity or "warning"`), so the two disagree for such a rule. Both fields are documented in `scorecard-and-rules.mdx` and `cluster-configuration.mdx`, so removing them needs `error` change records.
