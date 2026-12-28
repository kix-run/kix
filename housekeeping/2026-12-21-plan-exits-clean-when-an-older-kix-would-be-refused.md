# 2026-12-21 · `cli/kix-cli/src/commands/deploy/stops.rs` · `kix plan` only warns when `kix deploy` would refuse an older Kix, and does not exit 3.

`stops::warn` prints that `kix deploy` and `kix rollback` will refuse, because a newer minor of Kix made the last deploy, but `kix plan` still exits 0 or 2. A CI job that deploys when the plan exits 2 then runs a deploy that fails. Exit 3 means "the deploy would stop", and `kix plan` uses it for a refused write and for a stateful migration that nobody accepted. The two checks that refuse a deploy before it plans disagree on the exit code.
