+++
kind = "fixed"
packages = ["experimental/rabbitmq-cluster"]
+++
`rabbitmq-cluster` runs RabbitMQ 4.4.2 instead of 4.4.1. The first deploy after you upgrade restarts the RabbitMQ pods one at a time, and queues, messages, users, and policies stay. The release fixes bugs that users of quorum queues can hit: a new quorum queue in a mixed-version cluster could start with a Raft machine version that its leader's node did not support, and CLI commands and replica operations failed for quorum queues whose virtual host and queue names together were longer than 255 bytes. The release adds no feature flag, so the operator still does not enable `rabbitmq_4.4.0`.
