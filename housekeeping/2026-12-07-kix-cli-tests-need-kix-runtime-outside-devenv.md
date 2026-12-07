# 2026-12-07 · `cli/kix-cli/tests/upgrade_test.rs` · Most upgrade tests fail outside devenv unless `KIX_RUNTIME_DIR` points at a Kix runtime.

With `CARGO_TARGET_DIR` outside the checkout and no devenv shell, `cargo test -p kix-cli --test upgrade_test` fails 30-odd tests with `NotFound { searched: ["KIX_RUNTIME_DIR (not set)", ".../target/debug/libexec/kix"] }`. Setting `KIX_RUNTIME_DIR` to an installed release's `libexec/kix` makes them pass. The failure reads like a broken change, and the tests do not say what they need.
