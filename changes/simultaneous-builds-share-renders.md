+++
kind = "fixed"
+++
`kix` commands that build at the same time no longer get in each other's way when they need the same new Helm chart. Before, one of them could stop with `platform mismatch` and `Required system: 'kix-helm'`. In rare cases, every later build then failed with `file '…-helm-render-….json' does not exist`, also with `--no-cache`. A store in that state repairs itself with the next build.
