+++
kind = "fixed"
+++
`kix upgrade` now lists an object as changed when only the way Kix deploys it changed, such as its readiness rule. Before, it left these objects out, and only `kix plan` showed the change.
