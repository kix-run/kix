+++
kind = "silent"
packages = ["experimental/rabbitmq-cluster"]
+++
`rabbitmq-cluster` runs RabbitMQ 4.4.2, whose management HTTP API answers `400 Bad Request` to a request body that holds a field the API does not know. Before, it ignored such a field. Before you upgrade, check that your scripts and tools send only the fields the API documents for each endpoint, such as the body of `PUT /api/queues/{vhost}/{name}` or `POST /api/exchanges/{vhost}/{name}/publish`, and remove any others. The publish endpoint also refuses a short string property, such as the routing key or `message_id`, longer than 255 bytes.
