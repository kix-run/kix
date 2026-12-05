# 2026-12-05 · `cli/kix/src/plan/decide.rs` · An object whose fields another manager took is never replaced.

Kix replaces an object only when a revision's applied hash matches the live object. When another field manager took one of Kix's fields, no hash matches, so a fixed-field change is applied in place and Kubernetes refuses it. The refusal text then tells the reader to delete the object and deploy again, which Kix could have done itself once the reader had accepted losing the other manager's change.
