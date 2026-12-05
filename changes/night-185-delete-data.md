+++
kind = "changed"
cli = ["kix plan", "kix deploy", "kix rollback"]
+++
A plan that deletes objects holding data now starts with a `This deploy deletes data` section. It lists each object the prune deletes that holds data, or that may hold data because Kix cannot tell, and says what happens to that data. For a PersistentVolumeClaim, Kix reads the reclaim policy of the bound volume. `kix deploy` and `kix rollback` repeat the names on the line right before they ask to go on, and print the line with `--yes` too. The Kix operator logs the same line, and its `PruneStart` event becomes a warning. Kix asks for no extra flag.
