# 2026-12-22 · `kix/lib/vocab/expose.nix` · Behind an external load balancer, the policy on an exposed pod allows every address.

With `out.externalRouter` (an AWS Application Load Balancer), `kix.expose`
admits `world` on the exposed port, because the addresses of the load
balancer change and lie anywhere in the VPC's subnets. The AWS security groups
still limit who connects. Pods and nodes of the cluster can reach the port
too. `cluster.network` has no option for the subnets of the load balancers.
