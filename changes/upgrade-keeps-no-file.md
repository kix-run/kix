+++
kind = "silent"
cli = ["kix deploy", "kix plan", "kix upgrade"]
+++
`kix deploy` no longer stops when an upgrade of Kix includes a change to stored data that no one acknowledged. The deploy goes on, and the plan warns about each object whose stored data may move to a newer version, when its package records a `dataVersion`. For any other package, read the release notes that `kix upgrade` marks `moves stored data`. If a CI job deploys with `--yes`, nobody may see that warning, so read the output of `kix plan` before you merge an upgrade, and take a backup first if you may need to go back. `kix upgrade` no longer writes `kix-upgrade.json`. The next upgrade deletes an existing file, and `kix deploy` and `kix plan` ignore it. If a program reads the file, use `kix upgrade -o json` instead. An unfinished upgrade now continues only on the computer that started it.
