+++
kind = "silent"
packages = ["experimental/rabbitmq-cluster"]
+++
`rabbitmq-cluster` runs RabbitMQ 4.4.2, whose management HTTP API answers `400 Bad Request` to a policy request that holds a field the API does not know, where it used to ignore that field. Other endpoints can refuse such a field too. Before you upgrade, check that the scripts and tools that create policies send only the fields the API documents, and remove any others. The publish endpoint also refuses a routing key, or another short string property such as `message_id`, longer than 255 bytes, with `400 Bad Request`.
