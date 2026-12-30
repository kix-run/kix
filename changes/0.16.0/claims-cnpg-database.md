+++
kind = "fixed"
packages = ["experimental/cnpg-database"]
+++
The build now refuses two `cnpg-database` instances that name the same `user` or `database` on one cluster, with `[K8890]`. CloudNativePG manages only the first of them, so the deploy of the second did not finish. Both options default to the instance name, so instances of the same name in two namespaces also count. Set a different name in one of them.
