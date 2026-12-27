+++
kind = "added"
library = ["kix.operandPolicy"]
+++
`kix.operandPolicy` takes `outside`, a list of what the selected pods reach outside the cluster over TCP. An entry is a port, or `{ hosts; port; }` when the package knows the host. Use it for an address that comes from an instance's settings, such as an object store or a mail server. `egressIntents` takes any other egress rule in the form of `meta.network.intents`.
