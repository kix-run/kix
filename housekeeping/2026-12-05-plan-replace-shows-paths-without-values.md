# 2026-12-05 · `cli/kix/src/plan/document.rs` · The plan names the fixed fields a replace is for and shows no values for them.

`replaces[].fields` lists paths such as `spec.selector`. The revision stores a hash of each value, so the plan cannot print the deployed value beside the new one from the record. The package diff above the `↻` line shows the change when the build comparison has the old build, and shows nothing when it does not.
