+++
kind = "changed"
+++
When `kix plan` or `kix deploy --dry-run` rejects `-o json` or `-o yaml` (`[K2184]`), the `help:` line now shows how to get the plan as JSON or YAML: save a plan file with `kix plan --out FILE.kixplan` and run `kix inspect FILE.kixplan --plan` (add `-o yaml` for YAML).
