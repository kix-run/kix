+++
kind = "added"
packages = ["experimental/vcluster"]
library = ["kix.contracts.experimental.cluster"]
+++
`packages.experimental.vcluster` runs a virtual Kubernetes cluster inside a host namespace using open-source vCluster 0.38.0, one virtual cluster per instance. It provides the new `kix.contracts.experimental.cluster` contract: an in-cluster API server URL (`inClusterEndpoint`), an administrator kubeconfig Secret (`credentials`), and `facts` such as the virtual cluster's Kubernetes version and cluster domain. Choose `store` when creating an instance. `"sqlite"` (the default) runs one control-plane replica at availability `"none"`, and `"etcd"` deploys three control-plane replicas on a three-member etcd StatefulSet at availability `"pod"`, `"node"`, or `"zone"`. Kix rejects any other combination because vCluster does not migrate data between stores. When host network policies are enabled, Kix allows pods in the virtual cluster to reach their own CoreDNS and API server. `NetworkPolicy` resources created inside the virtual cluster sync to the host to control all other pod traffic.
