+++
kind = "added"
packages = ["experimental/strimzi-kafka-operator", "experimental/kafka-cluster", "experimental/kafka-topic", "experimental/kafka-user"]
library = ["kix.contracts.experimental.kafka"]
+++

Kix can now run Apache Kafka. `packages.experimental.strimzi-kafka-operator` installs the Strimzi operator, `packages.experimental.kafka-cluster` runs a Kafka cluster with TLS, passwords, permissions, metrics, and alerts, and `packages.experimental.kafka-topic` declares one topic. `packages.experimental.kafka-user` gives one application its own login, with access only to the topics and consumer groups you name. Packages that need Kafka read `kix.contracts.experimental.kafka`, so a Kafka that Kix does not run can answer with `kix.mkImport`.
