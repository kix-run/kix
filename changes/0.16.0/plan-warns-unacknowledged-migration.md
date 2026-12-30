+++
kind = "fixed"
cli = ["kix plan"]
+++
`kix plan` now says when `kix deploy` would refuse to start because `kix-upgrade.json` lists a data migration that no one has acknowledged. The plan lists each migration and the `kix upgrade --acknowledge` command to run before `kix deploy`, and `kix plan` exits with code 3, as it does for any plan whose deploy would stop. Previously, the plan looked clean and exited 0 or 2, and the deploy then refused before contacting the cluster.
