+++
kind = "fixed"
packages = ["experimental/rabbitmq-cluster"]
+++

`rabbitmq-cluster` now gives every quorum queue copies on up to three nodes (`quorum_queue.continuous_membership_reconciliation`). Before, a queue made while there was one node kept its only copy after `replicas` was raised, and the next change to the instance could then leave the first pod stopping for up to seven days. The next deploy restarts each RabbitMQ node once, one at a time. An instance with one replica does not answer while its node restarts.

If you raised `replicas` from one before this update, give the old queues their copies before you deploy. `rabbitmqctl list_queues name members` shows a queue with one copy. For each node you added, run `rabbitmq-queues grow <node> all` in one of the new pods, with the node's name as `rabbitmqctl cluster_status` gives it. The same commands free a pod that is already stuck.
