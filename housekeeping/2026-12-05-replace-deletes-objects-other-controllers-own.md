# 2026-12-05 · `cli/kix/src/cluster/ops/resources.rs` · A replace with a foreground delete also deletes dependents another controller made.

A replace of a kind whose record says `owned: deleted` or `owned: none` uses a foreground delete. Kubernetes then deletes every object whose owner reference names the replaced object, including ones another controller set there, such as a Certificate that names a Service as its owner. The plan line speaks only of pods.
