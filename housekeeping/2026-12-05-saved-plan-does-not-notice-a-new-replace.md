# 2026-12-05 · `cli/kix/src/plan/objects.rs` · A saved plan still matches when a write turns into a replace.

`objects::digest` covers which objects a deploy writes and leaves out `replace`. `kix deploy --plan` therefore accepts a plan reviewed as an apply in place when the live plan now deletes the object and creates it again. A replace that deletes data still stops at the stateful replacement gate. Any other replace, such as one that restarts a Deployment's pods, runs without having been reviewed.
