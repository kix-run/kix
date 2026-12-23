# 2026-12-23 · `kix/packages/experimental/aws-load-balancer-controller` · Changing `clusterName` leaves every load balancer running in AWS.

The controller finds its load balancers, target groups, and security groups by
a tag with the cluster's name. After a change of `clusterName` it finds none of
the old ones, creates new ones, and never deletes the old ones, which AWS keeps
billing. `kix plan` shows a changed argument on a Deployment and nothing else.
Only the package's header and the guide warn about it.

Options, none chosen yet:

1. An option of a package can be declared fixed after the first deploy, and
   `kix plan` compares it with the value in the last revision. This also helps
   other packages with a name that data hangs on, and needs new state in the
   revision and a rule in the CLI.
2. The package writes the name into an object that Kubernetes does not let
   change, such as an immutable ConfigMap, so the deploy fails. This needs no
   library change, but the error comes at apply time and does not say why.
3. The controller package takes the name from `cluster.name` or a cluster
   option, so it changes only with the cluster. EKS names and Kix names often
   differ, so many users would have to set it anyway.
4. Leave it to the documentation, as now.
