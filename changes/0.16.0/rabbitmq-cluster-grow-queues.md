+++
kind = "silent"
packages = ["experimental/rabbitmq-cluster"]
+++
If you raised `replicas` of a `rabbitmq-cluster` from one, give the old queues their copies before you deploy this release. `rabbitmqctl list_queues name members` shows a queue with one copy. For each node you added, run `rabbitmq-queues grow <node> all` in one of the new pods, with the node's name as `rabbitmqctl cluster_status` gives it. Otherwise the restart that this release needs can leave the first pod stopping for up to seven days. The same commands free a pod that is already stuck.

The first deploy restarts each RabbitMQ node once, one at a time. An instance with one replica does not answer while its node restarts. After that, RabbitMQ gives every quorum queue copies on up to three nodes by itself (`quorum_queue.continuous_membership_reconciliation`), also when you raise `replicas` later.
