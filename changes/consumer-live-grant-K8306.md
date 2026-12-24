+++
kind = "error"
library = ["kix.interface"]
cli = ["kix plan", "kix deploy", "kix rollback"]
state = true
id = "K8306"
permanent = true
+++
`kix plan`, `kix deploy`, and `kix rollback` refuse a consumer cluster's build that is outside what its platform grants it now. Until now, Kix checked a consumer only when it was built, against the interface file in its own repository, so an old or edited copy could deploy into namespaces that the platform had since taken back. A platform's `Activation` record now holds each consumer's grant, and Kix compares the build's objects with it. If a build is refused, replace the interface file with the platform's current one and build again, or ask the team that runs the platform to grant what the consumer needs. The check starts once the platform has been deployed with this version of Kix. Until then, a consumer deploys as before and Kix prints a warning. You can upgrade the platform and its consumers in any order.
