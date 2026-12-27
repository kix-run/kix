+++
kind = "added"
packages = ["experimental/cnpg-database"]
+++
`cnpg-database` no longer needs a `password` dependency when it runs in the namespace of its `cnpg-cluster`. Without one, CloudNativePG makes the password and writes the Secret that applications read. When `user` is the owner of the database that the cluster creates at bootstrap (`app` by default), that is the `<cluster>-app` Secret, so an application can use that database without a second role.
