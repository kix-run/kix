+++
kind = "added"
library = ["kix.endpoints", "kix.mergeArgs"]
+++
Package authors can use `kix.endpoints` to read a store's address; nothing changes for clusters. `parseUrl` reads an http or https URL into its scheme, host, and port, and uses the scheme's port when the URL has none. `parseHostPort` reads `host[:port]`. `isClusterHost` tells a host inside the cluster from one outside it. `egressEnforced` says whether the cluster blocks outgoing traffic that no policy allows, and `platformIntentCovers` whether a platform intent already opens it. `cnpg-cluster`, `victoria-metrics-cluster`, `velero`, `tempo`, `infisical-operator`, and `loki` use these functions instead of their own copies. A `kix.mergeArgs` entry may now set its own `id`. Use it to give the flags a package starts refusing in one release their change record's id, while the other refusals keep theirs.
