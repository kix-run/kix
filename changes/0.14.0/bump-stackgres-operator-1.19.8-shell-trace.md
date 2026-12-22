+++
kind = "changed"
packages = ["experimental/stackgres-operator"]
+++
From StackGres 1.19.8, the containers of `SGCluster` Pods and `SGDbOps` Jobs no longer log each shell command they run. To log the commands of `SGDbOps` Jobs again, set `env.APP_OPTS = ''-Dquarkus.log.category."io.stackgres.dbops".level=TRACE''` on `experimental/stackgres-operator`. For the `patroni` container, use the category `io.stackgres.patroni` and restart the `SGCluster`. These logs include the values of the variables the scripts use, so check them for sensitive data before you share them.
