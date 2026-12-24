+++
kind = "added"
library = ["kix.operandPolicy"]
+++
Network rules have a new egress target, `to = "internet"`. It allows only public addresses: not the cluster, private networks, or a cloud's metadata server. Use it in `meta.network.intents`, in a platform intent, or with `kix.operandPolicy` for software that connects to addresses its users type in, such as webhooks and uptime checks. `to = "world"` still allows private addresses outside the cluster.
