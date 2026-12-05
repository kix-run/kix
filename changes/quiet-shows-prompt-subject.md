+++
kind = "fixed"
cli = ["-q", "kix deploy", "kix rollback", "kix gc"]
+++
With `-q` (`--quiet`), `kix deploy`, `kix rollback`, and `kix gc` now show the changes you are confirming before they prompt. `kix deploy` and `kix rollback` print the plan (including any objects that pruning leaves on the cluster), and `kix gc` prints the objects and deployment records to delete. Previously, `-q` hid that output, so the prompt asked you to confirm changes you could not see. `-q` still hides it when the command does not prompt, such as with `--yes`, `--dry-run`, or non-interactive stdin.
