+++
kind = "fixed"
library = ["kix.untrackedRef"]
+++
`kix.untrackedRef` now exists in cluster definitions and cluster modules, so `env.<NAME>.valueFrom.secretKeyRef = { name = kix.untrackedRef "<secret>"; key = "<key>"; }` works there. The option descriptions of many packages already told you to write it, and it failed with `attribute 'untrackedRef' missing`.
