+++
kind = "added"
cli = ["kix inspect"]
+++
`kix inspect <FILE>` summarizes and verifies a plan file (`.kixplan`) or bundle (`.kixbundle`) offline, without a project or cluster connection, and exits `1` if any integrity check fails. Pass `-o json` or `-o yaml` for machine-readable summary output, `--plan`, `--graph`, `--receipt`, `--warnings`, or `--object <ID>` to print a single section as JSON or YAML, or `--unpack <DIR>` to extract `header.json` and the embedded files into a directory. To list a cluster's resources (which `kix inspect <CLUSTER>` did before Kix 0.10), use `kix list resources <CLUSTER>`.
