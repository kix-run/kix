# 2026-12-16 · `docs/src/command-output/tutorials/19-scorecards/` · The captured output on tutorial 12 was recorded before scorecard errors became error records.

A scorecard finding at `error` now stops the build with a record that names its rule, instance, and object, and `kix check -o sarif` names rules without the `scorecard/` prefix. The captures that `12-scorecards-and-compile-time-policy.mdx` imports come from the kix-examples project and still show the older output. They need regenerating from kix-examples.
