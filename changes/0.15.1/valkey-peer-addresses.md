+++
kind = "fixed"
packages = ["valkey"]
+++
With Sentinel on, a replica also takes over when DNS does not answer, for example because a node failed that ran the primary and a DNS pod. Before, Sentinel waited for each name lookup and could then refuse every replica for as long as the node was away. The pods now keep each other's addresses in an `/etc/hosts` of their own. The first deploy after the upgrade restarts the pods one at a time.
