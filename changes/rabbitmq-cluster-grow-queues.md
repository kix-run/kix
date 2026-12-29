+++
kind = "fixed"
packages = ["experimental/rabbitmq-cluster"]
+++

With more than one replica, `rabbitmq-cluster` gives every quorum queue copies on up to three nodes (`quorum_queue.continuous_membership_reconciliation`). Before, a queue made while there was one node kept its only copy after `replicas` was raised, and the first pod could then take up to seven days to stop. The pods restart one at a time with this update, and RabbitMQ copies queues that have fewer than three copies.
