+++
kind = "changed"
packages = ["experimental/rabbitmq-cluster"]
+++
`rabbitmq-cluster` runs RabbitMQ 4.4.2, which closes a user's connections in a virtual host when you change or clear that user's permissions or topic permissions there, as RabbitMQ already does when it deletes the user. Applications that hold such a connection reconnect after a permission change. Updating permissions to the values they already have closes no connection.
