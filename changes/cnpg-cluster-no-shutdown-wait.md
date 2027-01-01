+++
kind = "fixed"
packages = ["cnpg-cluster"]
+++
`kix deploy` no longer fails while a `cnpg-cluster` instance made before CloudNativePG 1.31 waits for its clients to disconnect. Such a `Cluster` still has the old default, `smartShutdownTimeout: 180`, stored in its spec. A stopping instance with open connections then refused new ones for three minutes, and the deploy stopped waiting before the instance restarted. The package now sets `smartShutdownTimeout` to `0`, which is the default for new clusters since 1.31, so a stopping instance disconnects its clients at once. To give clients time to finish, set `extraSpec.smartShutdownTimeout` to a number of seconds well below 180.
