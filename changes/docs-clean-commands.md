+++
kind = "added"
+++
`kix export <cluster> --interface <consumer>` prints a platform cluster's generated consumer interface JSON (or writes it to `--out <file>`) without running `nix eval`. `kix out <cluster> <instance> [<field>] [--parts]` prints an instance's exported `out` attributes, a dotted field such as `iamPolicies`, or its package part names (`raw`), supporting `text`, `json`, and `yaml` output.
