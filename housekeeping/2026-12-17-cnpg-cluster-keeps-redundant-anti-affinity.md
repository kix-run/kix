# 2026-12-17 · `kix/packages/stable/cnpg-cluster` · At `node` the Cluster carries a required hostname anti-affinity that the derived spread already enforces.

`additionalPodAntiAffinity` (`separateNodes` in `default.nix`) keeps two
instances off one node. Since the derived spread sets `minDomains`, the spread
alone does that, so the rule repeats it. Removing it changes the instances'
pod template, and CloudNativePG then restarts every instance, so it stays
until a change that restarts the instances anyway.
