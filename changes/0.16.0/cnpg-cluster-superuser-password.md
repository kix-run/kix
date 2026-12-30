+++
kind = "added"
packages = ["cnpg-cluster"]
+++
`cnpg-cluster` takes an optional `superuserPassword` dependency: a secret with the keys `username` (always `postgres`) and `password`. With it, the `postgres` superuser can sign in over the network with that password. `kix deploy` waits for the secret before it changes the Cluster, which it does not do for a secret named in `extraSpec.superuserSecret`.
