# 2026-12-23 · `cli/kix/src/cluster/readiness/declared.rs` · A deploy succeeds when the controller cannot create the load balancer of an Ingress.

`is_immediate_kind` counts an Ingress as ready as soon as it exists. That is right for an in-cluster proxy such as ingress-nginx, which may never write an address. It is wrong for the AWS Load Balancer Controller, where each Ingress needs its own Application Load Balancer. On an EKS cluster, an Ingress with a subnet that does not exist got the event `FailedBuildModel` and no address, and `kix deploy` and `kix status` both reported it as ready. A Service of type `LoadBalancer` and a Gateway wait for their address.

An Ingress cannot declare its own readiness either, because no readiness rule can wait for a field to exist: `equals` needs a known value, and `notEquals` counts a missing field as ready. The kind is also skipped before any declared rule is read.
