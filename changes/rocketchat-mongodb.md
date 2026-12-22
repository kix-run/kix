+++
kind = "added"
packages = ["experimental/psmdb-operator", "experimental/psmdb-cluster", "experimental/psmdb-database", "experimental/rocketchat"]
library = ["kix.contracts.experimental.mongodbDatabase"]
+++

Kix can now run MongoDB and Rocket.Chat. `packages.experimental.psmdb-operator` installs the Percona Operator for MongoDB, `packages.experimental.psmdb-cluster` runs a MongoDB replica set with scheduled backups to an S3 store, metrics, and alerts, and `packages.experimental.psmdb-database` gives one application its own database and user on it. `packages.experimental.rocketchat` runs the Rocket.Chat team chat server on such a database, and can keep uploaded files in an S3 bucket and send mail. Packages that need MongoDB read `kix.contracts.experimental.mongodbDatabase`, so a MongoDB server that Kix does not run can answer with `kix.mkImport`.
