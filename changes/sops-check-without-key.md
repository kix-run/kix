+++
kind = "added"
cli = ["kix check"]
+++
`kix check` now checks each Secret's SOPS file without decrypting it and adds a `sops` row to its output. Because `sops` leaves key names and file structure in plain text, this check needs no decryption key. It fails on nested or empty values (`[K6746]`), YAML files with keys outside the first document (`[K3761]`), and declared keys missing from the file (`[K4586]`), and warns when the file has top-level keys that the Secret does not declare (`keys` on `scope.mkSecret`, which a package may set from one of its options). It reads YAML and JSON files only. Files in another format, files it cannot parse, and files missing from the local machine are skipped and counted separately (`skipped` and `not_read` in JSON output), with no warning. Local runs of `kix plan` and `kix deploy` also check file structure before `sops` asks for a decryption key.
