+++
kind = "error"
packages = ["experimental/cnpg-database"]
id = "K4578"
permanent = true
+++
If a `cnpg-database` has a `password` dependency and its `user` is the owner of the database that the `cnpg-cluster` creates at bootstrap (`app` by default), set `extraSpec.bootstrap.initdb.secret.name = "<namespace>-<instance>-role"` on the `cnpg-cluster`, with the namespace and name of the `cnpg-database`. This keeps the password you have. CloudNativePG gives that owner the password in `<cluster>-app` whenever a primary starts, so after a failover the password of the dependency stopped working. Kix now fails the build with `[K4578]`.

To use the password in `<cluster>-app` instead, remove the `password` dependency and deploy. Until CloudNativePG applies `<cluster>-app` again, PostgreSQL has the old password and applications cannot log in, so run this right after the deploy: `kubectl -n <namespace> annotate --overwrite secret <cluster>-app password-applied="$(date +%s)"`.
