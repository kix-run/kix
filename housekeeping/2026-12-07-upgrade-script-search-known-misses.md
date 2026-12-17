# The upgrade's script search misreads some command lines

`kix upgrade` searches a project's scripts for the commands and flags that
change records name (`cli/kix-cli/src/commands/upgrade/search.rs`). It
splits lines into words and does not parse them as a shell would, so it gets
these cases wrong:

- An entry with a flag that takes no value, followed by another word, reads
  that word as the flag's value. `kix deploy --dry-run prod` in a record
  would then require `prod` after `--dry-run`. The search could ask clap
  whether the flag takes a value (`Arg::get_num_args`, `takes_values`).
- A short flag joined to its value (`-ojson`) does not match `-o json`, and
  a value joined to a pipe (`-o json|jq`) does not match either.
- For an entry that names only a flag, the search takes the first flag with
  that spelling anywhere in the command tree. A short form such as `-o`
  found on an unrelated command can give the wrong long spelling.
- A cluster or argument named `kix` ends the scan of a command, so flags
  after it are not seen.
