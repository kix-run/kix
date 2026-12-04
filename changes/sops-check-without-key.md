+++
kind = "added"
+++
`kix check` reads the SOPS file of each Secret without decrypting it, so it needs no key, and reports in a new `sops` row. It fails on a file with a nested or empty value (`[K6746]`), which `kix plan` and `kix deploy` already refused. It warns about a top-level key in the file that `keys` on `scope.mkSecret` does not list, and about a value that was a number when the file was encrypted, because `sops` keeps the number and drops its spelling (`007` becomes `7`). A local deploy now runs the shape check before `sops` asks for a key.
