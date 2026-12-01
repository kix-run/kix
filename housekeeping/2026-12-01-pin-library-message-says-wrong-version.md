# 2026-12-01 · `cli/kix-core/src/pin_library.rs` · An error says a library "older than 0.8" publishes no version, but 0.7 publishes one.

The message at `pin_library.rs:707` names the wrong release, so a user on 0.7 reads a reason that is not true for them.
