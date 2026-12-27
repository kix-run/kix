+++
kind = "added"
packages = ["experimental/cnpg-database", "experimental/cnpg-pooler", "cnpg-cluster"]
+++
A `cnpg-database` whose `user` is the owner of the database that the `cnpg-cluster` creates at bootstrap (`app` by default) no longer needs a `password` dependency in the cluster's namespace. Its credentials are then the Secret that CloudNativePG writes for that owner, `<cluster>-app` by default, so an application can use that database without a second role. `cnpg-cluster` and `cnpg-pooler` publish that database, its owner, and the Secret's name as `out.application`.
