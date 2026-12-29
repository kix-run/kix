+++
kind = "fixed"
packages = ["experimental/prometheus-default-rules", "experimental/prometheus-operator"]
+++

With `networkPolicy.enable`, Prometheus and VMAgent can now scrape the kubelets, etcd, kube-controller-manager, kube-scheduler, and kube-proxy on clusters with standard `NetworkPolicy` objects, such as GKE and EKS. The rules opened these ports to pods, but these components run on the nodes' network, so the policy blocked the scrape. The rules now open them on the nodes, or on the addresses in `monitors.<component>.endpoints`. `prometheus-default-rules` no longer adds ingress policies for these components in `kube-system`, which had no effect. Your own monitor of a component on the nodes gets the same rule with the annotation `kix.run/scrapes-node-port`, set to its port.
