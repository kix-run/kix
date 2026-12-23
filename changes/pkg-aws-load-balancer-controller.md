+++
kind = "added"
packages = ["experimental/aws-load-balancer-controller"]
library = ["kix.expose", "meta.loadBalancerClass"]
+++
`packages.experimental.aws-load-balancer-controller` installs the AWS Load Balancer Controller 3.8.0, which creates Network and Application Load Balancers for Services, Ingresses, and Gateways on Amazon EKS. `out.iamPolicies` holds the IAM policy the controller's role needs. `kix.expose` can route through its Application Load Balancer. When you remove a Service of its class together with the controller, `kix deploy --prune` deletes the Service first, so its load balancer goes too. In a cluster with this package, `kix check` warns about a Service of type `LoadBalancer` that sets no `loadBalancerClass` (`library.loadBalancerClassMissing`), because the controller ignores that Service. It also warns about an Ingress that serves plain HTTP although its instance has a `clusterIssuer` (`library.clusterIssuerUnused`), because an Application Load Balancer does not use certificates from cert-manager.
