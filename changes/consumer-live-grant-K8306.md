+++
kind = "error"
library = ["kix.interface"]
cli = ["kix plan", "kix deploy", "kix rollback"]
state = true
id = "K8306"
permanent = true
+++
`kix plan`, `kix deploy`, and `kix rollback` refuse a consumer cluster's build that has objects in namespaces its platform does not grant it now, more namespaces than the platform allows, or cluster-scoped objects it does not grant. They also refuse a consumer that the platform's live deploy does not have. Until now, Kix checked a consumer only when it was built, against its own copy of the interface file, so an old or edited copy could deploy into a namespace that the platform had since taken back. A platform's `Activation` record now holds the namespaces and cluster-scoped objects of each consumer, and Kix compares the build with them when it connects to the cluster (`kix plan --offline` and `--read-only` do not). If a build is refused, ask the team that runs the platform to grant the objects, or replace the interface file with the platform's current one and remove them. The objects are checked once the platform has been built and deployed with this version of Kix. Until then, Kix prints a warning and deploys the consumer as before, so you can upgrade a platform and its consumers in any order.
