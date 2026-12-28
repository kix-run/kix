+++
kind = "error"
id = "K1868"
cli = ["kix upgrade --acknowledge"]
remove-in = "0.17"
+++
`kix upgrade --acknowledge` was removed. Delete it from your scripts and CI jobs. `kix deploy` no longer waits for it. `kix plan` and `kix deploy` now warn when a deploy may move stored data to a newer version.
