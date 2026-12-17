# A change record's `cli` field mixes uses that break with output that changed

The `cli` field of a change record (`changes/README.md`) lists the commands
and flags a change touches. Two different facts end up in it. Some entries
say that a script using the command may break, such as a removed flag or a
new required argument. Others say only that the command prints something
different, such as `cli = ["kix plan"]` for a change to the plan's text.

`kix upgrade` searches a project's scripts for these entries
(`cli/kix-cli/src/commands/upgrade/search.rs`, `needle`). It cannot tell
the two apart from the entry, so it uses the record's kind as a stand-in: a
command with no flag is searched for only in an `error` or `silent` record.
A breaking record that also lists a command whose output merely changed
still sends users to every script that runs that command.

A later record format could split the field in two: one list for uses that
break, which the upgrade searches for, and one for output that changed,
which only the CI check of `cli/kix-cli/tests/snapshots/cli_surface.snap`
needs. Released records would keep the current reading.
