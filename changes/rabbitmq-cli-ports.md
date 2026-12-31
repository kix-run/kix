+++
kind = "fixed"
packages = ["experimental/rabbitmq-cluster"]
+++
`rabbitmqctl` answers at once in a cluster with several nodes. Commands that ask every node, such as `rabbitmqctl list_queues`, waited 60 seconds and could miss the queues of other nodes, because the network policy did not open the ports that the nodes answer on (TCP 35672 to 35682).
