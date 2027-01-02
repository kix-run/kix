+++
kind = "added"
packages = ["experimental/vcluster"]
+++
`vcluster` has the option `affinity` for the control-plane pods. It can keep the control plane of a virtual cluster and a database that runs inside on different nodes, so that losing one node stops only one of them.
