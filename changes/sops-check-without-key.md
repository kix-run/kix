+++
kind = "added"
cli = ["kix check"]
+++
`kix check` now inspects YAML and JSON SOPS files without decrypting them and adds a `sops` row when any Secret uses SOPS. Because `sops` leaves key names and file structure in plain text, this check needs no decryption key. It fails on nested or empty (`null`) values (`[K6746]`), YAML files with keys outside the first document (`[K3761]`), and declared keys missing from the file (`[K4586]`). It warns when the file has keys not listed in the Secret's `keys` (set on `scope.mkSecret` or a package option). Other formats, unparseable files, and files without a `sops` block are counted as `skipped`, and files absent from the local machine are counted as `not_read`, with no warning or error. Local `kix plan` and `kix deploy` runs also check file structure before `sops` asks for a decryption key.
