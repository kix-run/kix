+++
kind = "added"
+++
`kix check` reads the SOPS file of each Secret without decrypting it, so it needs no key, and reports in a new `sops` row. The row also says how many SOPS files are not on this machine and were not checked (`not_read` in JSON). It fails on a file with a nested or empty value (`[K6746]`), which `kix plan` and `kix deploy` already refused. It warns about a top-level key in the file that `keys` on `scope.mkSecret` does not list. A local deploy now runs the shape check before `sops` asks for a key.
