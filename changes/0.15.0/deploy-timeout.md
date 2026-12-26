+++
kind = "fixed"
cli = ["--timeout"]
+++
`kix deploy --timeout` and `kix gc --timeout` now wait as long as you ask. Before, Kix gave up on an object after five minutes in total, so `--timeout 15m` made no difference to a slow first start or a slow cleanup. Without `--timeout`, the limits stay the same: three minutes without progress, and five minutes in total for each object.
