+++
kind = "added"
packages = ["experimental/aws-load-balancer-controller"]
library = ["kix.expose", "scope.mkCRD"]
cli = ["kix deploy", "kix status"]
+++
`kix deploy` waits until an Ingress that `kix.expose` routes through a load balancer outside the cluster, such as an AWS Application Load Balancer, has an address in `status.loadBalancer.ingress`. If the address does not appear, the deploy fails, and the message names the Ingress and says where to find the reason. `kix status` shows such an Ingress as not ready. Every other Ingress is still ready as soon as it exists. A custom resource can use the same rule: `readiness = { path = "/status/address"; present = true; }` waits until a status field holds a value that is not `null` or empty.
