+++
kind = "fixed"
packages = ["experimental/rabbitmq-cluster"]
+++

With more than one replica, `rabbitmq-cluster` gives every quorum queue copies on up to three nodes (`quorum_queue.continuous_membership_reconciliation`). Before, a queue made while there was one node kept its only copy after `replicas` was raised, and the first pod could then take up to seven days to stop. The deploy with this change restarts the nodes of such an instance once, one at a time, and RabbitMQ then copies the queues that have fewer than three copies. An instance with one replica stays as it is.

If you raised `replicas` from one before this update, give the old queues their copies before you deploy. Otherwise the first pod, which still has the old setting, can wait up to seven days before it restarts. `rabbitmqctl list_queues name members` shows a queue with one copy. For each node that you added, run `rabbitmq-queues grow <node> all` in a RabbitMQ pod, with the node's name as `rabbitmqctl cluster_status` gives it.
