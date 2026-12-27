+++
kind = "added"
library = ["networkPolicy.platformIntents", "meta.network"]
+++
An egress rule with `to = "pods"` in `networkPolicy.platformIntents` or `meta.network.intents` can now name the pods it opens, with `namespace`, `podSelector` (pod labels), or both. Without them it opens every pod, as before.
