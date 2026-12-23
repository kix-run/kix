+++
kind = "fixed"
cli = ["kix status"]
+++
`kix status --from-objects` now reads a YAML file with more than 1,024 objects. Before, it refused the file with `budget breached: Documents`.
