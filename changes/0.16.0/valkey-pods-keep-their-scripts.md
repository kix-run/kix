+++
kind = "fixed"
packages = ["valkey"]
+++
A Valkey pod now keeps the scripts and probes it started with. Before, Kubernetes changed them in the pods that an upgrade had not replaced yet. When a new pod took minutes to start, the old pods failed their probes, clients got no answer, and an upgrade could stop until you deleted pods by hand. An init container now copies the files into the pod. They come from the ConfigMap `<instance>-files`, a new name for `<instance>-config`, so that this upgrade does not change the running pods either. The old ConfigMap stays until a prune deletes it. The pods restart once, one at a time. With `sentinel.enabled = false`, Valkey does not answer while its one pod restarts.
